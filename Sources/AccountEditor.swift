import SwiftUI
import AppKit

// Only the editor holds pending secrets. Login, Profile and history contain references.
private struct HTTPSDraft {
    var managed = true
    var replacing = false
    var token = ""
    var confirmed = false
}

struct AccountEditor: View {
    @ObservedObject var session: Session
    @ViewState private var draft: Profile
    @ViewState private var logins: [Login]
    @ViewState private var active: UUID
    @ViewState private var message: String?
    @ViewState private var pending: [UUID: HTTPSDraft]
    @ViewState private var saving = false
    @Environment(\.dismiss) private var dismiss
    private let editing: Bool

    init(session: Session, account: Profile) {
        self.session = session
        let existing = session.accounts.contains { $0.id == account.id }
        editing = existing
        _draft = State(initialValue: account)
        _logins = State(initialValue: account.logins)
        var fields: [UUID: HTTPSDraft] = [:]
        for login in account.logins where login.method == .https {
            fields[login.id] = HTTPSDraft(managed: !existing || login.credential != nil)
        }
        _pending = State(initialValue: fields)
        let selected = account.logins.first {
            $0.host == session.repo?.remoteHost && $0.method == session.repo?.transport.accountMethod
        }
        _active = State(initialValue: selected?.id ?? account.id)
    }

    private var selected: Login {
        logins.first { $0.id == active } ?? logins[0]
    }

    private var platforms: [String] {
        let existing = session.accounts.flatMap(\.logins).map(\.host)
        return Set(existing + [session.repo?.remoteHost ?? ""]).filter { !$0.isEmpty }.sorted()
    }

    private var removesCredential: Bool {
        let previous = Set(draft.logins.compactMap { $0.credential?.id })
        let retained = Set(logins.compactMap { login in
            pending[login.id]?.replacing == true ? nil : login.credential?.id
        })
        return !previous.isSubset(of: retained)
    }

    private func binding(for id: UUID) -> Binding<HTTPSDraft> {
        Binding(get: { pending[id] ?? HTTPSDraft() }, set: { value in
            guard let i = logins.firstIndex(where: { $0.id == id }), logins[i].method == .https else { return }
            if !value.managed { logins[i].credential = nil }
            pending[id] = value
            message = nil
        })
    }

    private func update(_ value: Login) {
        guard let i = logins.firstIndex(where: { $0.id == value.id }) else { return }
        let prior = logins[i]
        var next = value
        // Never carry an entered token or a confirmation to a different destination.
        if value.method != prior.method || value.host != prior.host || value.httpsUser != prior.httpsUser {
            next.credential = nil
            let mode = prior.method != .https || pending[prior.id]?.managed != false
            pending[prior.id] = value.method == .https ? HTTPSDraft(managed: mode) : nil
        }
        logins[i] = next
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(editing ? "编辑账号" : "添加账号", systemImage: "person.crop.circle")
                    .font(.system(size: 20, weight: .semibold))
                Spacer()
                Button { draft.favorite.toggle() } label: {
                    Label(draft.favorite ? "已收藏" : "收藏", systemImage: draft.favorite ? "star.fill" : "star")
                        .foregroundStyle(draft.favorite ? Color.orange : .secondary)
                }.buttonStyle(.plain)
            }.padding(.horizontal, 24).padding(.vertical, 18)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    identity
                    Divider()
                    loginControls
                    let login = selected
                    LoginForm(login: Binding(get: {
                        logins.first { $0.id == login.id } ?? login
                    }, set: update), platforms: platforms, authorization: binding(for: login.id))
                        .id(login.id)
                }.padding(.horizontal, 24).padding(.vertical, 18)
            }
            Divider()
            HStack(spacing: 12) {
                if saving {
                    ProgressView().controlSize(.small)
                    Text("正在核对并保存账号…").foregroundStyle(.secondary)
                } else if let message {
                    Text(message).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                } else if removesCredential {
                    Text("保存会移除旧托管凭据。请在受影响的仓库重新应用账号后再推送。")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                } else {
                    let count = editing ? session.referencedCount(draft) : 0
                    Text(count > 0 ? "已关联 \(count) 个仓库。保存后需重新应用才会更新 Git。" : "保存账号不会修改仓库的 Git 设置。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 2)
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存账号") { save() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(session.busy)
            }.padding(.horizontal, 24).padding(.vertical, 16)
        }
        .disabled(saving).interactiveDismissDisabled(saving)
        .frame(width: 592, height: selected.method == .ssh || selected.method == .https ? 664 : 536)
        .textFieldStyle(.roundedBorder).tint(.indigo)
        .onChange(of: draft) { message = nil }
        .onChange(of: logins) { message = nil }
        .onDisappear { pending.removeAll() }
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                AccountField("账号备注", "例如，研发部", $draft.label)
                AccountField("分组", "可选，自定义分组", $draft.group)
                Menu {
                    ForEach(Set(session.accounts.map(\.group) + ["公司", "个人", "客户"]).filter { !$0.isEmpty }.sorted(), id: \.self) { name in
                        Button(name) { draft.group = name }
                    }
                } label: { Image(systemName: "chevron.down.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("选用已有分组")
            }
            AccountField("提交姓名", "提交记录中的姓名", $draft.name)
            AccountField("提交邮箱", "该平台账号绑定的邮箱", $draft.email)
        }
    }

    private var loginControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("登录方式", systemImage: "key").font(.headline).foregroundStyle(.indigo)
                Spacer()
                Button { addLogin() } label: {
                    Label("添加登录方式", systemImage: "plus")
                }.buttonStyle(.borderless)
            }
            if logins.count > 1 {
                HStack {
                    Picker("选择登录方式", selection: $active) {
                        ForEach(logins) { item in
                            let method = item.method.supportsLogin ? item.method.title : "仅署名"
                            let managed = item.method == .https && pending[item.id]?.managed != false
                            Text("\(method)  ·  \(item.host.isEmpty ? "未填写主机" : item.host)" + (managed ? "  ·  托管" : "")).tag(item.id)
                        }
                    }.labelsHidden()
                    Button(role: .destructive) {
                        guard logins.count > 1, let i = logins.firstIndex(where: { $0.id == active }) else { return }
                        pending[active] = nil
                        logins.remove(at: i)
                        active = logins[min(i, logins.count - 1)].id
                        message = nil
                    } label: {
                        Label("移除此项", systemImage: "minus.circle")
                    }.help("保存后移除这条登录设置及相应的托管凭据，SSH 密钥文件保留")
                }
            }
        }
    }

    private func addLogin() {
        let previous = selected
        let host = previous.host.isEmpty ? (session.repo?.remoteHost ?? "") : previous.host
        let other: Transport = previous.method == .ssh ? .https : .ssh
        let endpoint = Login(host: host, method: other)
        logins.append(endpoint)
        active = endpoint.id
        message = nil
    }

    private func save() {
        guard !saving && !session.busy else { return }
        var account = draft
        account.logins = logins.map { entry in
            var item = entry
            item.inferRemote()
            if item.method != .ssh {
                item.sshKey = ""
                item.sshUser = nil
                item.keyPage = nil
                item.expectedUser = nil
                item.useSSHConfig = false
            }
            if item.method != .https && item.method != .http { item.httpsUser = "" }
            if item.method != .https { item.credential = nil }
            return item
        }
        account = account.normalized()
        var seen = Set<String>()
        var tokens: [UUID: String] = [:]
        var entries = account.logins
        for (index, item) in entries.enumerated() {
            let input = logins[index]
            func reject(_ issue: String) {
                active = input.id
                message = logins.count > 1 ? "第 \(index + 1) 项 · \(issue)" : issue
            }
            guard item.method == input.method else {
                reject("地址与所选协议不同，请核对主机名和登录协议。")
                return
            }
            var single = account
            single.logins = [item]
            let duplicate = !seen.insert(item.destination).inserted
            if let issue = duplicate ? "同一主机和协议已有登录方式。" : single.validationError {
                reject(issue)
                return
            }
            let auth = pending[input.id] ?? HTTPSDraft()
            guard item.method == .https, auth.managed else {
                entries[index].credential = nil
                continue
            }
            if let ref = item.credential, !auth.replacing,
               ref.accountID == account.id, ref.host == item.host, ref.username == item.httpsUser { continue }
            guard HTTPSCredential.validToken(auth.token) else {
                reject("请填写个人访问令牌，不能包含空白、控制字符或超过 4096 字节。")
                return
            }
            guard HTTPSIdentity.supports(item.host) || auth.confirmed else {
                reject("此主机无法自动核验身份，请确认令牌属于所填的账号和主机。")
                return
            }
            let ref = HTTPSCredential(id: UUID(), accountID: account.id, host: item.host, username: item.httpsUser)
            entries[index].credential = ref
            tokens[ref.id] = auth.token
        }
        account.logins = entries
        if let issue = session.validationIssue(account) { message = issue; return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await session.saveManaged(account, tokens: tokens)
                pending.removeAll()
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

private extension Login {
    var resolvedHost: String {
        var item = self
        item.inferRemote()
        return item.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    mutating func inferRemote() {
        let text = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.contains("://") || text.contains(":") && (text.contains("@") || text.contains("/")) else { return }
        let parsed = GitEngine.address(text)
        guard !parsed.host.isEmpty else { return }
        host = parsed.host
        method = parsed.transport.accountMethod
    }
}

private struct AccountField: View {
    let title: String
    let prompt: String
    @Binding var text: String

    init(_ title: String, _ prompt: String, _ text: Binding<String>) {
        self.title = title
        self.prompt = prompt
        _text = text
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(title).foregroundStyle(.secondary).frame(width: 72, alignment: .leading)
            TextField(prompt, text: $text).accessibilityLabel(title)
        }
    }
}

private struct LoginForm: View {
    @Binding var login: Login
    let platforms: [String]
    @Binding var authorization: HTTPSDraft
    @ViewState private var preset: String
    @ViewState private var generating = false
    @ViewState private var publicKey: KeyTools.PublicKey?
    @ViewState private var keyMessage: String?
    @ViewState private var copyMessage: String?

    init(login: Binding<Login>, platforms: [String], authorization: Binding<HTTPSDraft>) {
        self._login = login
        self.platforms = platforms
        self._authorization = authorization
        let host = login.wrappedValue.host
        _preset = State(initialValue: ["github.com", "gitee.com", "gitlab.com"].contains(host) ? host : "")
    }

    private func optional(_ field: WritableKeyPath<Login, String?>) -> Binding<String> {
        Binding(get: { login[keyPath: field] ?? "" }, set: { login[keyPath: field] = $0 })
    }

    private var keyPage: String {
        let custom = login.keyPage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return custom.isEmpty ? KeyTools.defaultPage(for: login.host) ?? "" : custom
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("平台").foregroundStyle(.secondary).frame(width: 72, alignment: .leading)
                Picker("平台", selection: $preset) {
                    Text("GitHub").tag("github.com")
                    Text("Gitee").tag("gitee.com")
                    Text("GitLab").tag("gitlab.com")
                    Text("自定义").tag("")
                }.labelsHidden().pickerStyle(.segmented)
                    .onChange(of: preset) { _, value in
                        login.host = value
                        login.keyPage = nil
                    }
            }
            if preset.isEmpty {
                HStack {
                    AccountField("主机", login.method.supportsLogin ? "域名、IP、主机:端口，或粘贴仓库地址" : "本地仓库可留空", $login.host)
                        .onChange(of: login.host) { previous, value in
                            // Leave a partially typed URL intact until the user finishes editing.
                            if value.count > previous.count + 1 || !value.hasPrefix(previous) && !previous.hasPrefix(value) {
                                login.inferRemote()
                            }
                        }
                    if !platforms.isEmpty {
                        Menu("常用主机") {
                            ForEach(platforms, id: \.self) { host in
                                Button(host) { login.host = host; login.keyPage = nil }
                            }
                        }.fixedSize()
                    }
                }
            }
            HStack {
                Text("协议").foregroundStyle(.secondary).frame(width: 72, alignment: .leading)
                Picker("协议", selection: $login.method) {
                    Text("HTTPS").tag(Transport.https)
                    Text("SSH").tag(Transport.ssh)
                    Text("HTTP").tag(Transport.http)
                    Text("仅署名").tag(Transport.other)
                }.labelsHidden().pickerStyle(.segmented)
            }
            switch login.method {
            case .ssh:
                sshFields
            case .http, .https:
                AccountField("用户名", "平台登录名，请勿输入密码或令牌", $login.httpsUser)
                if login.method == .http {
                    note("HTTP 不加密凭据。建议优先使用 HTTPS 或 SSH。")
                } else {
                    httpsFields
                }
            default:
                note("适用于 git://、本地仓库及其他未提供登录设置的协议。只改提交姓名和邮箱。")
            }
        }
        .sheet(isPresented: $generating) {
            NewKeySheet { login.sshKey = $0 }
        }
    }

    @ViewBuilder private var httpsFields: some View {
        HStack(spacing: 8) {
            Text("认证方式").foregroundStyle(.secondary).frame(width: 72, alignment: .leading)
            Picker("认证方式", selection: Binding(
                get: { authorization.managed },
                set: { value in
                    if value != authorization.managed { authorization = HTTPSDraft(managed: value) }
                }
            )) {
                Text("GitPick 托管").tag(true)
                Text("系统凭据").tag(false)
            }.labelsHidden().pickerStyle(.segmented)
        }
        if authorization.managed {
            let host = login.resolvedHost
            let user = login.httpsUser.trimmingCharacters(in: .whitespacesAndNewlines)
            let guide = TokenGuide(host: host)
            let valid = guide != nil && !user.isEmpty
            if login.credential != nil && !authorization.replacing {
                HStack {
                    Label("已绑定托管凭据", systemImage: "lock.shield").foregroundStyle(.secondary)
                    Spacer()
                    Button("更换令牌") { authorization.replacing = true }
                }.padding(.leading, 80)
            } else {
                HStack(spacing: 8) {
                    Text("访问令牌").foregroundStyle(.secondary).frame(width: 72, alignment: .leading)
                    SecureField(valid ? "个人访问令牌（PAT）" : "请先填写主机和用户名", text: Binding(
                        get: { authorization.token },
                        set: { value in
                            var next = authorization
                            next.token = value
                            next.confirmed = false
                            authorization = next
                        }
                    )).accessibilityLabel("访问令牌").disabled(!valid)
                    TokenPageButton(guide: guide)
                    if login.credential != nil {
                        Button("保留原令牌") { authorization = HTTPSDraft() }
                    }
                }
                if let guide {
                    Text(guide.permissions)
                        .font(.callout).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 80).textSelection(.enabled)
                } else {
                    note("填写有效的 HTTPS 主机后，可打开令牌页面查看所需权限。")
                }
                if HTTPSIdentity.supports(host) {
                    note("请先确认浏览器登录的是目标账号。保存时 GitPick 会核对用户名，验证通过后将令牌存入 macOS 钥匙串。")
                } else if valid {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("此主机不支持自动核验。请确认令牌归属，避免以其他账号推送。")
                            .font(.caption).foregroundStyle(.orange)
                        Toggle("我已核对 \(host) 上的账号 @\(user) 与令牌归属", isOn: $authorization.confirmed)
                            .toggleStyle(.checkbox).disabled(authorization.token.isEmpty)
                    }.padding(.leading, 80)
                }
            }
            note("应用到仓库后，GitPick 凭据助手只使用该账号的钥匙串令牌。凭据不可用时停止认证。")
        } else {
            note("由系统或 IDE 提供凭据，实际登录账号可能与用户名不同。若需隔离同一主机的多个账号，请选「GitPick 托管」。")
        }
    }

    @ViewBuilder private var sshFields: some View {
        AccountField("平台账号", "可选，用于核对远端识别出的用户名", optional(\.expectedUser))
        if preset.isEmpty || !(login.sshUser ?? "").isEmpty {
            AccountField("SSH 用户", "可选，留空沿用仓库地址的用户", optional(\.sshUser))
        }
        HStack {
            AccountField("私钥", "~/.ssh/id_ed25519", $login.sshKey)
            Button("选择…") { chooseKey() }
            Button("生成…") { generating = true }
        }
        publicKeyInfo
        if preset.isEmpty || !(login.keyPage ?? "").isEmpty {
            AccountField("密钥设置页", "可选，填写自建平台的 HTTPS 网页地址", optional(\.keyPage))
        }
        HStack(spacing: 16) {
            if let url = KeyTools.pageURL(keyPage) {
                Link(destination: url) { Label("打开密钥设置页", systemImage: "arrow.up.right.square") }
                    .help(url.absoluteString)
            }
            Toggle("兼容 SSH 别名和跳板机", isOn: $login.useSSHConfig).toggleStyle(.checkbox)
        }.padding(.leading, 80).font(.callout)
        note(login.useSSHConfig
             ? "请仅对可信主机启用。切换时从 SSH 配置读取连接参数，仍使用所选私钥。"
             : "默认直连主机。将对应公钥添加到平台账号后，再使用 Git 推送。")
    }

    @ViewBuilder private var publicKeyInfo: some View {
        HStack(spacing: 8) {
            if let key = publicKey {
                Text(key.fingerprint).font(.system(size: 10.5, design: .monospaced))
                    .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                    .help("同名 .pub 公钥指纹 · " + key.fingerprint)
                Spacer(minLength: 0)
                Button(copyMessage ?? "复制公钥") {
                    let board = NSPasteboard.general
                    board.clearContents()
                    copyMessage = board.setString(key.text, forType: .string) ? "已复制" : "复制失败"
                }.controlSize(.small)
            } else if let keyMessage {
                Text(keyMessage).foregroundStyle(.secondary)
            } else {
                Text("选择私钥后可查看同名 .pub 公钥指纹。").foregroundStyle(.secondary)
            }
        }.font(.caption).padding(.leading, 80)
            .task(id: login.sshKey) {
                publicKey = nil
                keyMessage = nil
                copyMessage = nil
                let path = login.sshKey.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !path.isEmpty else { return }
                do {
                    try await Task.sleep(for: .milliseconds(180))
                    let key = try await Task.detached {
                        let file = (path as NSString).expandingTildeInPath
                        if file.hasPrefix("/"), !file.lowercased().hasSuffix(".pub"), let issue = Profile.keyProblem(file) {
                            throw KeyTools.Issue(issue)
                        }
                        return try KeyTools.publicKey(for: file)
                    }.value
                    guard !Task.isCancelled else { return }
                    publicKey = key
                } catch {
                    if !Task.isCancelled { keyMessage = error.localizedDescription }
                }
            }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true).padding(.leading, 80)
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.title = "选择 SSH 私钥"
        panel.prompt = "选择私钥"
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ssh")
        panel.showsHiddenFiles = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let file = panel.url { login.sshKey = file.path }
    }
}

private struct TokenPageButton: View {
    let guide: TokenGuide?
    @Environment(\.openURL) private var openURL
    @ViewState private var openFailed = false

    private var label: some View {
        HStack(spacing: 4) {
            Text("获取令牌")
            Image(systemName: "arrow.up.right").imageScale(.small).accessibilityHidden(true)
        }
    }

    var body: some View {
        Group {
            if let guide, !guide.shortcuts.isEmpty {
                Menu {
                    Button("打开 \(guide.page.absoluteString)") { open(guide.page) }
                    Divider()
                    ForEach(guide.shortcuts, id: \.url) { shortcut in
                        Button(shortcut.title) { open(shortcut.url) }
                    }
                } label: { label }
            } else {
                Button {
                    if let guide { open(guide.page) }
                } label: { label }
                .disabled(guide == nil)
            }
        }
        .fixedSize()
        .help(guide?.page.absoluteString ?? "请先填写有效的主机")
        .alert("无法打开令牌页面", isPresented: $openFailed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请检查默认浏览器设置，或在代码托管平台的个人设置中创建访问令牌。")
        }
    }

    private func open(_ url: URL) {
        openURL(url) { accepted in openFailed = !accepted }
    }
}

private struct NewKeySheet: View {
    let created: (String) -> Void
    @ViewState private var path = "~/.ssh/id_ed25519_gitpick_" + UUID().uuidString.prefix(8).lowercased()
    @ViewState private var passphrase = ""
    @ViewState private var confirmation = ""
    @ViewState private var unprotected = false
    @ViewState private var busy = false
    @ViewState private var issue: String?
    @Environment(\.dismiss) private var dismiss

    private var canGenerate: Bool {
        !busy && !path.isEmpty && (unprotected || !passphrase.isEmpty && passphrase == confirmation)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("生成 Ed25519 密钥", systemImage: "key.fill").font(.title2.bold())
            Text("将在本机创建私钥和同名 .pub 公钥。已有文件不会被覆盖，取消账号编辑也会保留新密钥。")
                .foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("私钥文件路径", text: $path)
                Button("选择目录…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.showsHiddenFiles = true
                    panel.canCreateDirectories = true
                    if panel.runModal() == .OK, let folder = panel.url {
                        let name = (path as NSString).lastPathComponent
                        path = folder.appendingPathComponent(name.isEmpty ? "id_ed25519_gitpick" : name).path
                    }
                }
            }
            if !unprotected {
                SecureField("密钥口令", text: $passphrase)
                SecureField("再次输入口令", text: $confirmation)
                if !confirmation.isEmpty && passphrase != confirmation {
                    Text("两次口令不一致。").font(.caption).foregroundStyle(.red)
                }
            }
            Toggle("不设置口令保护", isOn: $unprotected)
            if unprotected { Text("任何能读取此私钥的人都能使用它。").foregroundStyle(.orange) }
            if let issue { Text(issue).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("生成并选择") { generate() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!canGenerate)
            }
        }
        .disabled(busy).interactiveDismissDisabled(busy)
        .textFieldStyle(.roundedBorder).padding(24).frame(width: 468)
    }

    private func generate() {
        guard canGenerate else { return }
        let destination = (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        let password = unprotected ? "" : passphrase
        busy = true
        issue = nil
        Task {
            do {
                try await Task.detached { try KeyTools.generate(at: destination, passphrase: password) }.value
                passphrase = ""
                confirmation = ""
                created(destination)
                dismiss()
            } catch {
                issue = error.localizedDescription
                busy = false
            }
        }
    }
}

struct HelpView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("使用 GitPick 管理账号").font(.system(size: 21, weight: .semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    instructions
                }.padding(.trailing, 6)
            }
            HStack { Spacer(); Button("知道了") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.frame(width: 568, height: 540).padding(26)
    }

    @ViewBuilder private var instructions: some View {
        item("添加账号和登录方式", "每个账号填写一份提交姓名和邮箱，可添加多条不同主机或协议的登录方式。自建平台可粘贴克隆地址，分别设置 SSH 与 HTTPS 的主机和端口。")
        item("设置常用账号或临时换号", "打开仓库后指定常用账号。临时换号会持续到下一次切换或主动恢复，退出应用不会切回。默认账号与目录规则只用于推荐，不改写全局配置。")
        item("HTTPS 托管认证", "为每个账号填写自己的用户名和访问令牌。令牌存入 macOS 钥匙串。若平台不支持自动核验，请手动核对令牌归属。更换令牌后，需向关联仓库重新应用账号。")
        item("继续使用 IDE 和终端", "在「IDE 设置」页为已安装的 JetBrains IDE 开关 Use credential helper，下次启动 IDE 时生效。需要立即生效或使用自定义配置时，请在 IDE 的 Settings → Version Control → Git 勾选。VS Code 使用内置 Git。")
        item("SSH 与远端检查", "每个账号请选择独立私钥，将公钥添加到平台。别名或跳板机可启用兼容选项。远端可读不保证可以推送。")
        item("恢复历史设置", "撤销可恢复之前的配置，恢复常用账号会应用该账号最新资料。移除列表中的仓库不会修改 Git 文件。同仓库的多个工作树默认共享本地设置。")
        item("快速切换", "可从菜单栏切换账号，或在仓库目录使用 gitpick status 和 gitpick use。已有提交的作者不会改变。")
    }

    private func item(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.headline)
            Text(body).lineSpacing(3).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
