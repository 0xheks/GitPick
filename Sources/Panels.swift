import SwiftUI

struct Panels: View {
    @ObservedObject var session: Session
    let panel: Panel
    @ViewState private var excluded = Set<UUID>()
    @ViewState private var omitted = Set<URL>()
    @ViewState private var group = ""
    @ViewState private var selected: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            switch panel {
            case .scan: scan
            case .group(let ids): grouping(ids)
            case .batch(let ids, let account):
                batch(ids).onAppear { selected = account }
            case .history(let id):
                if let project = session.library.project(id) { history(project) }
            case .deleteAccount(let id):
                if let account = session.library.account(id) { deletion(account) }
            case .removeProject(let id):
                if let p = session.library.project(id) { remove(p) }
            case .results: results
            }
        }.padding(24).frame(width: 696).tint(indigo)
    }

    private func heading(_ title: String, _ hint: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: 21, weight: .bold))
            Text(hint).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }
    private var cancel: some View {
        Button("取消") { session.panel = nil }.keyboardShortcut(.cancelAction)
    }
    private func check<ID: Hashable>(_ id: ID, _ skip: Binding<Set<ID>>, enabled: Bool = true) -> some View {
        Toggle("包含此项", isOn: Binding(get: { enabled && !skip.wrappedValue.contains(id) },
            set: { value in
                if value { skip.wrappedValue.remove(id) } else { skip.wrappedValue.insert(id) }
            })).toggleStyle(.checkbox).labelsHidden().disabled(!enabled)
    }
    private var scan: some View {
        let chosen = session.candidates.filter { !omitted.contains($0.root) }
        return VStack(alignment: .leading, spacing: 16) {
            heading("发现 \(session.candidates.count) 个新仓库", "登记不会修改仓库的 Git 配置。 " + session.scanNote)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 9) {
                    ForEach(session.candidates, id: \.root) { s in
                        HStack {
                            check(s.root, $omitted)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(s.root.path).fontWeight(.medium)
                                Text(s.target).foregroundStyle(.secondary)
                                if let issue = s.setupIssue ?? s.sharedWarning { Text(issue).foregroundStyle(.orange) }
                            }
                            Spacer()
                        }
                        Divider()
                    }
                }
            }.frame(height: 328).card()
            HStack {
                Button(omitted.isEmpty ? "取消全选" : "全选") {
                    omitted = omitted.isEmpty ? Set(session.candidates.map(\.root)) : []
                }
                Spacer()
                cancel
                Button("登记 \(chosen.count) 个仓库") { session.importSelection(chosen) }
                    .buttonStyle(PrimaryButton()).disabled(chosen.isEmpty)
            }
        }
    }
    private func grouping(_ ids: [UUID]) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            heading("设置仓库分组", "将更新 \(ids.count) 个仓库的分组。留空即可取消分组。")
            TextField("分组名称", text: $group).controlSize(.large)
            HStack {
                Menu("已有分组") {
                    ForEach(Set(session.projects.map(\.group)).filter { !$0.isEmpty }.sorted(), id: \.self) { g in
                        Button(g) { group = g }
                    }
                }.fixedSize()
                Spacer()
                cancel
                Button("保存") { session.panel = nil; session.setGroup(group, ids: ids) }.buttonStyle(PrimaryButton())
            }
        }.onAppear { if ids.count == 1 { group = session.library.project(ids.first)?.group ?? "" } }
    }

    private func rows(_ ids: [UUID]) -> [BatchRow] {
        ids.compactMap { id in
            guard let project = session.library.project(id) else { return nil }
            return BatchRow(library: session.library, project: project, state: session.states[id], failure: session.failures[id], selection: selected)
        }
    }
    private func batch(_ ids: [UUID]) -> some View {
        let list = rows(ids)
        let available = list.filter { $0.reason == nil }
        let changes = available.filter { !excluded.contains($0.id) }
        return VStack(alignment: .leading, spacing: 15) {
            heading("批量设置常用账号", "仅修改勾选的仓库，同时应用提交署名与匹配的登录方式。每个仓库都可单独撤销。")
            Picker("使用账号", selection: $selected) {
                Text("按各仓库的推荐结果").tag(nil as UUID?)
                ForEach(session.accounts) { a in Text(a.label + "  ·  " + a.email + "  ·  " + a.platform).tag(Optional(a.id)) }
            }.controlSize(.large).onChange(of: selected) { _, _ in excluded.removeAll() }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(list) { row in
                        changeRow(row)
                        Divider()
                    }
                }
            }.frame(height: 310).card()
            HStack {
                Button(changes.count == available.count ? "取消全选" : "全选") {
                    excluded = changes.count == available.count ? Set(available.map(\.id)) : []
                }.disabled(available.isEmpty)
                Text("跳过 \(list.count - changes.count) 个").foregroundStyle(.secondary)
                Spacer()
                cancel
                Button("应用到 \(changes.count) 个仓库") { submit(list) }
                    .buttonStyle(PrimaryButton()).disabled(changes.isEmpty)
            }
        }
    }
    private func changeRow(_ row: BatchRow) -> some View {
        HStack(alignment: .top, spacing: 12) {
            check(row.id, $excluded, enabled: row.reason == nil)
            VStack(alignment: .leading, spacing: 4) {
                Text(row.project.root.path).fontWeight(.medium)
                if let state = row.state {
                    Text(state.target).foregroundStyle(.secondary)
                    if let reason = row.reason { Text("跳过 · " + reason).foregroundStyle(.secondary) }
                    else if let a = row.account, let login = a.resolved(for: state) {
                        let old = session.library.account(row.project.preferredID)?.label ?? "未指定"
                        Text("常用  \(old)  →  \(a.label)").foregroundStyle(indigo)
                        Text("\(state.name)  \(state.email)  ·  \(state.loginDescription)  →  \(a.name)  \(a.email)  ·  \(login.sshKey.nonEmpty ?? login.loginDescription)")
                        if login.credential != nil {
                            Text("仅向当前路径提供凭据，仓库内其他 HTTP 远程也会停用交互式登录。").foregroundStyle(.secondary)
                        } else if state.httpsBinding != nil { Text("应用后将退出 GitPick 托管。").foregroundStyle(.orange) }
                        if let warning = state.sharedWarning { Text(warning).foregroundStyle(.orange) }
                    }
                } else { Text(row.reason ?? "无法读取仓库").foregroundStyle(.orange) }
            }.fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
    private func submit(_ list: [BatchRow]) {
        var jobs = [(UUID, Profile, RepositoryState)]()
        var skipped = [String]()
        for row in list {
            if row.reason == nil, !excluded.contains(row.id), let account = row.account, let state = row.state {
                jobs.append((row.id, account, state))
            } else {
                skipped.append("跳过  \(row.project.root.path)  ·  " + (row.reason ?? "未勾选"))
            }
        }
        session.batch(jobs, skipped: skipped)
    }

    private var results: some View {
        let failures = session.results.filter { $0.hasPrefix("失败") }.count
        let successes = session.results.filter { $0.hasPrefix("成功") }.count
        return VStack(alignment: .leading, spacing: 15) {
            heading("批量设置结束", "成功 \(successes) 个  ·  失败 \(failures) 个")
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(session.results.indices, id: \.self) { i in
                        Text(session.results[i]).foregroundStyle(session.results[i].hasPrefix("失败") ? Color.orange : .primary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(height: 300).card()
            HStack { Spacer(); Button("完成") { session.panel = nil }.buttonStyle(PrimaryButton()) }
        }
    }

    private func describe(_ snapshot: GitSnapshot) -> String {
        let key = snapshot.key.map { (snapshot.user.map { $0 + " · " } ?? "") + $0 }
        let mode = snapshot.httpsBinding.map { "托管 · @" + $0.credential.username }
        return [snapshot.name ?? "继承姓名", snapshot.email ?? "继承邮箱", mode ?? key ?? snapshot.httpsUser ?? "继承登录设置"]
            .map { $0.isEmpty ? "显式空值" : $0 }.joined(separator: "  ·  ")
    }
    private func restore(_ action: ProjectAction, _ id: UUID) {
        session.panel = nil
        session.perform(action, on: id)
    }
    private func history(_ p: Project) -> some View {
        let current = session.states[p.id].map(GitSnapshot.init)
        let writable = current != nil && current == p.lastApplied
        return VStack(alignment: .leading, spacing: 16) {
            heading("切换历史", p.root.path + "\n保留最近 30 次变更。恢复会写入所选记录变更前的配置。")
            if !writable && !p.history.isEmpty {
                Text("仓库无法读取，或推送目标、受管配置在外部发生变化。请核对当前配置后再操作。").foregroundStyle(.orange)
            }
            if let original = p.original {
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("接管前配置").fontWeight(.semibold)
                        Text(describe(original)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("恢复并解除常用") { restore(.original, p.id) }.disabled(!writable || current?.targetID != original.targetID)
                }.card()
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if p.history.isEmpty { Text("暂无切换记录").foregroundStyle(.secondary) }
                    ForEach(p.history) { entry in
                        HStack {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(entry.label).fontWeight(.semibold)
                                Text(entry.date.formatted(date: .abbreviated, time: .standard)).font(.caption).foregroundStyle(.secondary)
                                Text("前  " + describe(entry.before))
                                Text("后  " + describe(entry.after)).foregroundStyle(.secondary)
                            }.textSelection(.enabled)
                            Spacer()
                            if current?.targetID == entry.before.targetID {
                                Button("恢复到变更前") { restore(.restore(entry.id), p.id) }.disabled(!writable)
                            } else { StatusTag("目标已变更", .orange) }
                        }
                        Divider()
                    }
                }
            }.frame(height: 280)
            HStack { Spacer(); Button("关闭") { session.panel = nil }.keyboardShortcut(.cancelAction) }
        }
    }

    private func deletion(_ a: Profile) -> some View {
        let refs = session.projects.filter { p in
            p.preferredID == a.id || p.temporaryID == a.id || p.pinnedIDs.contains(a.id) || session.states[p.id]?.matches(a) == true
        }
        let rules = session.library.rules.filter { $0.accountID == a.id }
        return VStack(alignment: .leading, spacing: 16) {
            heading("移除「\(a.label)」？", "关联的常用、临时、收藏和推荐设置会被取消。已有 Git 配置、SSH 密钥和其他应用的钥匙串条目保留。")
            if a.logins.contains(where: { $0.credential != nil }) {
                Text("同时删除此账号的 GitPick 托管令牌。对应仓库会停止托管认证，直到重新应用账号或恢复原始配置。").foregroundStyle(.orange)
            }
            Text("涉及 \(refs.count) 个已知仓库和 \(rules.count) 条匹配规则" + (session.library.defaultID == a.id ? "，包括默认推荐账号" : ""))
            if !refs.isEmpty || !rules.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(refs) { p in Text(p.root.path) }
                        ForEach(rules) { r in Text(r.title) }
                    }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }.frame(maxHeight: 190).card()
            }
            HStack {
                if !refs.isEmpty {
                    Button("先改绑仓库…") { session.panel = .batch(refs.map(\.id), nil) }
                }
                Spacer()
                cancel
                Button("移除账号", role: .destructive) { session.panel = nil; session.delete(a) }
            }
        }
    }
    private func remove(_ p: Project) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            heading("移除仓库登记？", p.root.path)
            Text("此操作会移除 GitPick 中的常用账号、收藏和切换历史。仓库文件和现有 Git 设置都会保留。")
            if p.lastApplied?.httpsBinding != nil {
                Text("移除登记后，托管助手将停止提供令牌。建议先恢复接管前配置或应用系统凭据模式。").foregroundStyle(.orange)
            }
            HStack {
                if p.original != nil { Button("先查看恢复记录…") { session.panel = .history(p.id) } }
                Spacer()
                cancel
                Button("移除登记", role: .destructive) { session.panel = nil; session.remove(p) }
            }
        }
    }
}
