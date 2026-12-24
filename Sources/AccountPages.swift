import AppKit
import SwiftUI

struct AccountsPage: View {
    @ObservedObject var session: Session
    @ViewState private var query = ""
    @ViewState private var favoritesOnly = false
    @ViewState private var group: String?

    private var filtered: [Profile] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return session.accounts.filter { profile in
            if let group, profile.group != group { return false }
            guard !favoritesOnly || profile.favorite else { return false }
            let fields = [profile.group, profile.label, profile.name, profile.email] + profile.logins.flatMap {
                [$0.host, $0.method.title, $0.httpsUser, $0.sshUser ?? "", $0.expectedUser ?? ""]
            }
            return term.isEmpty || fields.contains { $0.localizedCaseInsensitiveContains(term) }
        }.sorted {
            if $0.favorite != $1.favorite { return $0.favorite }
            return $0.label.localizedStandardCompare($1.label) == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text("账号管理").font(.system(size: 24, weight: .bold))
                    if !session.accounts.isEmpty {
                        Text("\(session.accounts.count) 个账号 · \(session.accounts.flatMap(\.logins).count) 条登录设置")
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if !session.accounts.isEmpty {
                    Picker("分组", selection: $group) {
                        Text("全部分组").tag(String?.none)
                        ForEach(Set(session.accounts.map(\.group)).sorted(), id: \.self) { name in
                            Text(name.isEmpty ? "未分组" : name).tag(Optional(name))
                        }
                    }.labelsHidden().frame(width: 126).controlSize(.large)
                    addAccount
                }
            }
            if session.accounts.isEmpty {
                VStack(spacing: 15) {
                    Spacer()
                    Image(systemName: "person.crop.circle.badge.plus").font(.system(size: 55))
                        .foregroundStyle(indigo.gradient).frame(width: 108, height: 98)
                        .background(indigo.opacity(0.10), in: RoundedRectangle(cornerRadius: 27)).padding(.bottom, 9)
                    Text("添加你的第一个账号").font(.system(size: 23, weight: .semibold))
                    Text("分别保存公司和个人的提交姓名、邮箱与登录方式。\n每个账号都可以添加多个主机和协议。")
                        .font(.system(size: 14)).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(5)
                    addAccount.padding(.top, 8)
                    Spacer()
                }.frame(maxWidth: .infinity)
            } else {
                let visible = filtered
                HStack(alignment: .top, spacing: 16) {
                    accountList(visible)
                    if let account = visible.first(where: { $0.id == session.selectedID }) ?? visible.first {
                        AccountDetail(session: session, account: account).id(account.id)
                    } else {
                        ContentUnavailableView {
                            Label("没有匹配的账号", systemImage: "magnifyingglass")
                        } actions: {
                            Button("清除筛选") { clearFilters() }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 26).padding(.top, 38).padding(.bottom, 20)
        .onChange(of: session.accounts.map(\.id)) { clearFilters() }
        .onChange(of: session.accounts.map(\.group)) { _, names in
            if let group, !names.contains(group) { self.group = nil }
        }
    }

    private var addAccount: some View {
        Button { session.newAccount() } label: {
            Label("添加账号", systemImage: "plus")
        }.buttonStyle(PrimaryButton()).disabled(session.busy)
    }

    private func clearFilters() {
        query = ""
        favoritesOnly = false
        group = nil
    }

    private func accountList(_ accounts: [Profile]) -> some View {
        let groups = Dictionary(grouping: accounts, by: \.group)
        return VStack(spacing: 12) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索账号或主机", text: $query).textFieldStyle(.plain)
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).help("清空搜索")
                    }
                }
                .padding(.horizontal, 8).frame(height: 30)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                Button { favoritesOnly.toggle() } label: {
                    Image(systemName: favoritesOnly ? "star.fill" : "star")
                        .foregroundStyle(favoritesOnly ? Color.orange : .secondary)
                }.buttonStyle(.plain).help(favoritesOnly ? "显示全部账号" : "只看收藏")
            }
            let selected = accounts.first(where: { $0.id == session.selectedID })?.id ?? accounts.first?.id
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(groups.keys.sorted(), id: \.self) { group in
                            Text(group.isEmpty ? "未分组" : group).font(.caption.weight(.medium))
                                .foregroundStyle(.secondary).lineLimit(1).padding(.top, 6).padding(.leading, 8)
                            ForEach(groups[group] ?? []) { account in
                                accountRow(account, active: selected == account.id).id(account.id)
                            }
                        }
                    }
                }
                .onAppear { if let selected { proxy.scrollTo(selected) } }
                .onChange(of: selected) { if let selected { proxy.scrollTo(selected) } }
            }
        }
        .frame(width: 200).card()
    }

    private func accountRow(_ account: Profile, active: Bool) -> some View {
        Button { session.selectedID = account.id } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    if account.favorite { Image(systemName: "star.fill").font(.caption).foregroundStyle(.orange) }
                    Text(account.label).font(.body.weight(.semibold))
                    Spacer(minLength: 0)
                    if session.library.defaultID == account.id {
                        Text("默认").font(.caption).foregroundStyle(indigo).fixedSize()
                    }
                }
                Text(account.email).font(.callout).foregroundStyle(.secondary).truncationMode(.middle)
            }
            .foregroundStyle(active ? indigo : Color.primary)
            .lineLimit(1).padding(.horizontal, 10).padding(.vertical, 9)
            .background(active ? indigo.opacity(0.11) : Color.clear, in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(account.label + " · " + account.email)
    }
}

private struct AccountDetail: View {
    @ObservedObject var session: Session
    let account: Profile
    @ViewState private var keyIssues: [String:String] = [:]

    private var related: [Project] {
        session.projects.filter { project in
            project.preferredID == account.id || project.temporaryID == account.id ||
            session.states[project.id]?.matches(account) == true
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 16) {
                    identity
                    Divider()
                    ForEach(account.logins) { login in
                        loginRow(login)
                    }
                }.card()
                repositories
            }
        }
        .task(id: session.busy ? nil : account) {
            guard !session.busy else { return }
            let paths = account.logins.filter { $0.method == .ssh }.map(\.sshKey)
            let problems = await Task.detached {
                var issues: [String:String] = [:]
                for path in Set(paths) { issues[path] = Profile.keyProblem(path) }
                return issues
            }.value
            if !Task.isCancelled { keyIssues = problems }
        }
    }

    private var identity: some View {
        let isDefault = session.library.defaultID == account.id
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Text(account.label).font(.system(size: 18, weight: .semibold)).lineLimit(1).help(account.label)
                Button {
                    session.update { store in
                        if let i = store.accounts.firstIndex(where: { $0.id == account.id }) {
                            store.accounts[i].favorite.toggle()
                        }
                    }
                } label: {
                    Image(systemName: account.favorite ? "star.fill" : "star")
                        .foregroundStyle(account.favorite ? Color.orange : .secondary)
                }.buttonStyle(.plain).help(account.favorite ? "取消收藏" : "收藏账号")
                Spacer(minLength: 0)
                Button("编辑") { session.editor = account }
                Menu {
                    Button(role: .destructive) { session.panel = .deleteAccount(account.id) } label: {
                        Label("删除账号…", systemImage: "trash")
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("更多账号操作")
            }
            Text("\(account.name)  ·  \(account.email)").textSelection(.enabled).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                session.update { $0.defaultID = isDefault ? nil : account.id }
            } label: {
                Label(isDefault ? "取消默认推荐" : "设为默认推荐", systemImage: isDefault ? "checkmark.circle.fill" : "circle")
            }.buttonStyle(.borderless).foregroundStyle(indigo)
                .help("默认推荐只在没有指定常用账号和目录规则时生效，不会改动 Git。")
        }.disabled(session.busy)
    }

    private func loginRow(_ login: Login) -> some View {
        var item = account
        item.logins = [login]
        let expected = login.expectedUser.map { " · 预期登录 \($0)" } ?? ""
        return HStack(alignment: .top, spacing: 11) {
            Image(systemName: login.credential != nil ? "lock.shield" : login.method == .ssh ? "key" : login.method.supportsLogin ? "globe" : "signature")
                .foregroundStyle(indigo).frame(width: 34, height: 34)
                .background(indigo.opacity(0.09), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(item.host.isEmpty ? "本地仓库" : item.host).font(.body.weight(.medium))
                        .lineLimit(1).truncationMode(.middle).help(item.host)
                    Spacer(minLength: 2)
                    Text(item.methodTitle).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                }
                if login.method == .https {
                    Text("@\(login.httpsUser) · " + (login.credential == nil ? "系统凭据" : "GitPick 托管"))
                        .font(.callout).foregroundStyle(.secondary)
                    if login.credential != nil {
                        let supported = HTTPSIdentity.supports(login.host)
                        Text(supported ? "支持平台账号核验" : "平台不支持自动核验，令牌归属需自行确认")
                            .font(.caption).foregroundStyle(supported ? Color.secondary : .orange)
                    }
                } else if login.method.supportsLogin {
                    Text(item.loginDescription + expected + (login.useSSHConfig ? " · 兼容 SSH 配置" : ""))
                        .font(.callout).foregroundStyle(.secondary).help(login.sshKey)
                }
                if let warning = keyIssues[login.sshKey] {
                    Label(warning, systemImage: "exclamationmark.triangle").font(.caption)
                        .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var repositories: some View {
        let projects = related
        let invalid = projects.filter { project in
            guard let state = session.states[project.id], let login = account.resolved(for: state) else { return false }
            return keyIssues[login.sshKey] != nil
        }.count
        return VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("关联仓库 · \(projects.count)").font(.headline)
                Spacer()
                Button("批量设为常用…") {
                    session.panel = .batch(session.projects.map(\.id), account.id)
                }.disabled(session.projects.isEmpty || session.busy)
            }
            if invalid > 0 {
                Label("\(invalid) 个仓库的 SSH 密钥需检查", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
            }
            if projects.isEmpty {
                Text("暂无使用此账号或将它设为常用的仓库。").foregroundStyle(.secondary)
            } else {
                ForEach(projects) { project in
                    projectRow(project)
                }
            }
        }.card()
    }

    private func projectRow(_ project: Project) -> some View {
        let state = session.states[project.id]
        let matching = state?.matches(account) == true
        let status = state.map { session.library.status(project, $0) }
        let unique = status?.match?.id == account.id
        let warning = status?.kind == .warning
        var labels = [String]()
        if project.preferredID == account.id { labels.append("常用") }
        if warning, let status { labels.append(status.title) }
        else if unique { labels.append(project.temporaryID == account.id ? "临时使用" : "当前") }
        else if matching { labels.append("待确认") }
        else if state == nil { labels.append("未读取") }
        else if project.temporaryID == account.id { labels.append("曾临时使用") }
        return Button { session.focus(project.id, accountID: account.id) } label: {
            HStack(spacing: 10) {
                Image(systemName: "folder").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(project.root.lastPathComponent).fontWeight(.medium)
                    Text((project.root.path as NSString).abbreviatingWithTildeInPath)
                        .font(.caption).foregroundStyle(.secondary).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Text(labels.joined(separator: " · ")).font(.caption).foregroundStyle(warning ? Color.orange : unique ? indigo : .secondary).fixedSize()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }.lineLimit(1).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(session.busy).help(project.root.path)
    }
}

struct RulesPage: View {
    @ObservedObject var session: Session
    @ViewState private var editor: RuleDraft?
    @ViewState private var removal: DirectoryRule?

    private var rules: [DirectoryRule] {
        session.library.rules.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text("匹配规则").font(.system(size: 24, weight: .bold))
                    Text("只在 GitPick 中推荐账号，不会自动切换或修改全局 Git 配置。").foregroundStyle(.secondary)
                }
                Spacer()
                if let account = session.selected ?? session.accounts.first {
                    Button {
                        editor = RuleDraft(accountID: session.library.defaultID ?? account.id)
                    } label: {
                        Label("添加规则", systemImage: "plus")
                    }.buttonStyle(PrimaryButton())
                } else {
                    Button { session.newAccount() } label: {
                        Label("添加账号", systemImage: "plus")
                    }.buttonStyle(PrimaryButton())
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 16) {
                        Label("默认推荐账号", systemImage: "person.crop.circle").font(.headline)
                        Spacer()
                        Picker("默认推荐账号", selection: Binding(
                            get: { session.library.defaultID },
                            set: { value in session.update { $0.defaultID = value } }
                        )) {
                            Text("不设置").tag(UUID?.none)
                            ForEach(session.accounts) { account in
                                Text(account.ruleTitle).tag(Optional(account.id))
                            }
                        }.labelsHidden().frame(width: 295).disabled(session.accounts.isEmpty)
                    }.card()
                    VStack(alignment: .leading, spacing: 15) {
                        Label("推荐规则 · \(rules.count)", systemImage: "folder").font(.headline)
                        if rules.isEmpty {
                            VStack(spacing: 10) {
                                Image(systemName: "folder.badge.plus").font(.system(size: 30)).foregroundStyle(indigo)
                                Text(session.accounts.isEmpty ? "先添加账号，再配置匹配规则。" : "可按目录、仓库分组或推送主机和协议推荐账号。")
                                    .foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity).padding(.vertical, 28)
                        } else {
                            ForEach(rules) { rule in
                                Divider()
                                ruleRow(rule)
                            }
                        }
                    }.card()
                    VStack(alignment: .leading, spacing: 7) {
                        Text("推荐顺序").font(.headline)
                        Text("仓库的常用账号优先。目录规则只取最接近仓库的一级，再与仓库分组、推送主机和协议一起匹配。各项推荐不同账号或账号不兼容时不推荐。没有匹配规则时才使用默认推荐账号。")
                            .foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                    }.padding(.horizontal, 4)
                }
            }
        }
        .padding(.horizontal, 26).padding(.top, 38).padding(.bottom, 20)
        .sheet(item: $editor) { draft in RuleEditor(session: session, draft: draft) }
        .alert("移除这条匹配规则？", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { rule in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                session.update { $0.rules.removeAll { $0.id == rule.id } }
            }
        } message: { rule in
            Text("移除「\(rule.title)」后，关联仓库可能匹配其他推荐账号。现有 Git 设置保持不变。")
        }
    }

    private func ruleRow(_ rule: DirectoryRule) -> some View {
        let account = session.library.account(rule.accountID)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(rule.group ?? rule.destination ?? rule.folder.lastPathComponent).fontWeight(.medium)
                    .truncationMode(.middle)
                Text(rule.kind == .folder ? (rule.folder.path as NSString).abbreviatingWithTildeInPath : rule.kind.rawValue)
                    .font(.callout).foregroundStyle(.secondary).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading).help(rule.title)
            Image(systemName: "arrow.right").foregroundStyle(.tertiary)
            VStack(alignment: .leading, spacing: 4) {
                Text(account?.label ?? "账号已移除").fontWeight(.medium)
                Text(account?.email ?? "请重新选择账号").font(.callout).foregroundStyle(.secondary).truncationMode(.middle)
            }
            .frame(width: 185, alignment: .leading).help(account?.ruleTitle ?? "")
            Button("编辑") { editor = RuleDraft(id: rule.id, folder: rule.kind == .folder ? rule.folder : nil, accountID: rule.accountID,
                                               kind: rule.kind, group: rule.group, destination: rule.destination) }
            Button(role: .destructive) { removal = rule } label: {
                Image(systemName: "trash")
            }.buttonStyle(.borderless).help("移除匹配规则")
        }.lineLimit(1)
    }
}

private extension Profile {
    var ruleTitle: String {
        let others = logins.count == 1 ? "" : " +\(logins.count - 1)"
        return "\(label) · \(platform) \(methodTitle)\(others) · \(email)"
    }
}

private enum RuleKind: String, CaseIterable {
    case folder = "目录"
    case group = "仓库分组"
    case host = "推送主机和协议"
}

private extension DirectoryRule {
    var kind: RuleKind { group != nil ? .group : destination != nil ? .host : .folder }
}

private struct RuleDraft: Identifiable {
    var id = UUID()
    var folder: URL?
    var accountID: UUID
    var kind: RuleKind = .folder
    var group: String?
    var destination: String?
}

private struct RuleEditor: View {
    @ObservedObject var session: Session
    @ViewState var draft: RuleDraft
    @Environment(\.dismiss) private var dismiss

    private var groups: [String] {
        Set(session.projects.map(\.group)).filter { !$0.isEmpty }.sorted()
    }

    private var destinations: [String] {
        let logins = session.library.account(draft.accountID)?.logins ?? []
        return Set(logins.filter { $0.method.supportsLogin && !$0.host.isEmpty }.map(\.destination)).sorted()
    }

    private var candidate: DirectoryRule? {
        var rule = DirectoryRule(id: draft.id, folder: URL(fileURLWithPath: "/"), accountID: draft.accountID)
        switch draft.kind {
        case .folder:
            guard let folder = draft.folder else { return nil }
            rule.folder = folder.resolvingSymlinksInPath()
        case .group:
            guard let group = draft.group, groups.contains(group) else { return nil }
            rule.group = group
        case .host:
            guard let destination = draft.destination, destinations.contains(destination) else { return nil }
            rule.destination = destination
        }
        return rule
    }

    private var conflict: Bool {
        guard let rule = candidate else { return false }
        return session.library.rules.contains { prior in
            guard prior.id != rule.id, prior.kind == rule.kind else { return false }
            switch rule.kind {
            case .folder: return prior.folder.resolvingSymlinksInPath().path == rule.folder.path
            case .group: return prior.group == rule.group
            case .host: return prior.destination == rule.destination
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(session.library.rules.contains { $0.id == draft.id } ? "编辑匹配规则" : "添加匹配规则")
                .font(.system(size: 20, weight: .semibold))
            Picker("规则类型", selection: $draft.kind) {
                ForEach(RuleKind.allCases, id: \.self) { kind in Text(kind.rawValue).tag(kind) }
            }.pickerStyle(.segmented).labelsHidden()
            Picker("推荐账号", selection: $draft.accountID) {
                ForEach(session.accounts) { account in
                    Text(account.ruleTitle).tag(account.id)
                }
            }
            switch draft.kind {
            case .folder: folderPicker
            case .group:
                Picker("仓库分组", selection: $draft.group) {
                    Text("选择分组").tag(String?.none)
                    ForEach(groups, id: \.self) { Text($0).tag(Optional($0)) }
                }.disabled(groups.isEmpty)
            case .host:
                Picker("推送目标", selection: $draft.destination) {
                    Text("选择主机和协议").tag(String?.none)
                    ForEach(destinations, id: \.self) { Text($0).tag(Optional($0)) }
                }.disabled(destinations.isEmpty)
            }
            if conflict {
                Text("此匹配条件已有规则，请编辑已有规则或选择其他条件。").foregroundStyle(.red)
            } else {
                Text(hint).foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存规则") { save() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(candidate == nil || conflict || session.library.account(draft.accountID) == nil || session.busy)
            }
        }.padding(24).frame(width: 484).tint(indigo)
        .onChange(of: destinations, initial: true) { _, choices in
            if !choices.contains(draft.destination ?? "") { draft.destination = choices.count == 1 ? choices.first : nil }
        }
        .onChange(of: groups, initial: true) { _, choices in
            if !choices.contains(draft.group ?? "") { draft.group = nil }
        }
    }

    private var hint: String {
        switch draft.kind {
        case .folder: return "规则适用于该目录及其子目录。仓库已设置的常用账号优先。"
        case .group: return groups.isEmpty ? "请先在仓库管理中给仓库设置分组。" : "同一分组内的仓库会匹配此规则，账号分组不影响匹配。"
        case .host: return destinations.isEmpty ? "请为账号添加 SSH、HTTPS 或 HTTP 登录方式。" : "按账号已登记的协议、主机和端口精确匹配推送目标。"
        }
    }

    private var folderPicker: some View {
        HStack(spacing: 12) {
            Image(systemName: "folder").foregroundStyle(indigo)
            Text(draft.folder?.path ?? "请选择仓库所在的目录").lineLimit(2).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading).help(draft.folder?.path ?? "")
            Button("选择目录…") {
                let panel = NSOpenPanel()
                panel.title = "选择匹配目录"
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.directoryURL = draft.folder
                panel.prompt = "选择目录"
                if panel.runModal() == .OK, let folder = panel.url {
                    draft.folder = folder.resolvingSymlinksInPath()
                }
            }
        }
    }

    private func save() {
        guard let rule = candidate, !conflict else { return }
        let saved = session.update { store in
            if let index = store.rules.firstIndex(where: { $0.id == rule.id }) {
                store.rules[index] = rule
            } else {
                store.rules.append(rule)
            }
        }
        if saved || session.error != nil { dismiss() }
    }
}
