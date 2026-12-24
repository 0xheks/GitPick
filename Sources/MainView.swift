import SwiftUI

private let mintLight = Color(red: 0.39, green: 0.97, blue: 0.78)
let indigo = Color(red: 0.32, green: 0.32, blue: 0.88)

struct PrimaryButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 20)
            .frame(height: 38)
            .background(indigo.gradient, in: RoundedRectangle(cornerRadius: 10))
            .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.76 : 1)
            .contentShape(Rectangle())
    }
}

extension View {
    func card() -> some View {
        padding(16)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.08)))
    }
}

struct StatusTag: View {
    let title: String
    let color: Color
    init(_ title: String, _ color: Color = .secondary) { self.title = title; self.color = color }
    init(_ status: IdentityStatus) {
        title = status.title
        switch status.kind {
        case .ready: color = Color(red: 0.07, green: 0.60, blue: 0.45)
        case .temporary: color = indigo
        case .neutral: color = .secondary
        case .warning: color = .orange
        }
    }
    var body: some View {
        Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1)
            .foregroundStyle(color).padding(.horizontal, 9).padding(.vertical, 5)
            .background(color.opacity(0.11), in: Capsule())
    }
}

struct MainView: View {
    @ObservedObject var session: Session
    @EnvironmentObject private var idea: IDEAHelper
    @ViewState private var targeted = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            VStack(spacing: 0) {
                Group {
                    switch session.page {
                    case .projects: ProjectsPage(session: session)
                    case .detail: ProjectDetail(session: session)
                    case .accounts: AccountsPage(session: session)
                    case .rules: RulesPage(session: session)
                    case .ides: IDEPage()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .disabled(session.busy)
                if session.busy || session.notice != nil {
                    Divider()
                    HStack(spacing: 10) {
                        if session.busy { ProgressView().controlSize(.small) }
                        else { Image(systemName: "info.circle").foregroundStyle(indigo) }
                        Text(session.progress ?? session.notice ?? "").lineLimit(2)
                        Spacer()
                        if session.cancellable { Button("停止") { session.stop() } }
                        if !session.busy { Button { session.notice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain) }
                    }.font(.callout).padding(.horizontal, 24).frame(height: 40)
                }
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 950, minHeight: 610)
        .ignoresSafeArea(.container, edges: .top)
        .overlay {
            if targeted { RoundedRectangle(cornerRadius: 15).strokeBorder(indigo, lineWidth: 4) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !session.busy, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            session.open(urls)
            return true
        } isTargeted: { targeted = $0 }
        .tint(indigo)
        .sheet(item: $session.editor) { AccountEditor(session: session, account: $0) }
        .sheet(item: $session.panel) { Panels(session: session, panel: $0) }
        .sheet(isPresented: $session.showHelp) { HelpView() }
        .alert("GitPick", isPresented: Binding(
            get: { session.error != nil }, set: { if !$0 { session.error = nil } }
        )) { Button("知道了") { session.error = nil } } message: { Text(session.error ?? "") }
        .onChange(of: session.error) { _, issue in
            if issue != nil { openWindow(id: "main"); NSApplication.shared.activate(ignoringOtherApps: true) }
        }
        .task(id: session.notice) {
            if let message = session.notice {
                try? await Task.sleep(for: .seconds(5))
                if !Task.isCancelled, session.notice == message { session.notice = nil }
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 41, height: 41)
                Text("GitPick").font(.system(size: 23, weight: .bold, design: .rounded))
            }.padding(.leading, 5).padding(.bottom, 23)
            nav("仓库管理", "folder", .projects, session.projects.count)
            nav("账号管理", "person.2", .accounts, session.accounts.count)
            nav("匹配规则", "slider.horizontal.3", .rules)
            nav("IDE 设置", "switch.2", .ides, idea.groups.isEmpty ? nil : idea.groups.count)
            Divider().overlay(.white.opacity(0.14)).padding(.vertical, 14)
            if !session.projects.isEmpty {
                Text("最近使用").foregroundStyle(.white.opacity(0.58)).font(.caption).padding(.horizontal, 11).padding(.bottom, 4)
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(session.projects.prefix(6)) { p in
                            Button { session.focus(p.id) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "arrow.triangle.branch")
                                        .foregroundStyle(session.projectID == p.id ? mintLight : Color.white.opacity(0.6))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(p.root.lastPathComponent).lineLimit(1)
                                        if session.projects.contains(where: { $0.id != p.id && $0.root.lastPathComponent == p.root.lastPathComponent }) {
                                            Text(p.root.deletingLastPathComponent().path).truncationMode(.head)
                                                .font(.caption).foregroundStyle(.white.opacity(0.65)).lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }.padding(.horizontal, 11).frame(minHeight: 33).contentShape(Rectangle())
                            }.help(p.root.path)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            Button { session.showHelp = true } label: {
                HStack {
                    Label("使用说明", systemImage: "questionmark.circle")
                    Spacer()
                    if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
                        Text("v" + version).font(.caption).foregroundStyle(.white.opacity(0.5))
                    }
                }.padding(11).contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain).foregroundStyle(.white)
        .padding(.horizontal, 13).padding(.top, 42).padding(.bottom, 12)
        .frame(width: 195).frame(maxHeight: .infinity)
        .background(LinearGradient(colors: [Color(red: 0.12, green: 0.14, blue: 0.29), Color(red: 0.075, green: 0.09, blue: 0.19)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .disabled(session.busy)
    }

    private func nav(_ title: String, _ icon: String, _ page: Page, _ count: Int? = nil) -> some View {
        let active = session.page == page || (page == .projects && session.page == .detail)
        return Button {
            session.page = page
            session.notice = nil
            if page == .accounts && session.selected == nil { session.selectedID = session.accounts.first?.id }
        } label: {
            HStack(spacing: 11) {
                Image(systemName: icon).frame(width: 19)
                Text(title).font(.system(size: 14, weight: .medium))
                Spacer()
                if let count { Text(String(count)).font(.callout.monospacedDigit()).opacity(0.75) }
            }
            .padding(.horizontal, 12).frame(height: 41)
            .background(active ? indigo : .clear, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
    }
}

struct ProjectMenu: View {
    @ObservedObject var session: Session
    let p: Project
    var body: some View {
        Button("修改分组…") { session.panel = .group([p.id]) }
        Button("切换历史…") { session.panel = .history(p.id) }
        Button("重新定位…") { session.relocate(p) }
        Divider()
        Button("移除登记…", role: .destructive) { session.panel = .removeProject(p.id) }
    }
}

private struct ProjectsPage: View {
    @ObservedObject var session: Session
    @ViewState private var query = ""
    @ViewState private var filter = 0
    @ViewState private var group: String?
    private var filtered: [Project] {
        session.projects.filter { p in
            if let group, group != p.group { return false }
            let state = session.states[p.id]
            let status = state.map { session.library.status(p, $0) }
            if filter == 1 && status?.requiresAttention == false { return false }
            if filter == 2 && status?.kind != .temporary { return false }
            if filter == 3 && p.preferredID != nil { return false }
            let fields: [String?] = [p.root.path, p.group, state?.target, state?.email, status?.match?.label, session.library.account(p.preferredID)?.label]
            return query.isEmpty || fields.compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text("仓库管理").font(.system(size: 24, weight: .bold))
                Spacer()
                if !session.projects.isEmpty {
                    Button { session.refresh() } label: { Image(systemName: "arrow.clockwise") }.help("刷新全部仓库  ⌘R")
                    Button("扫描目录…") { session.chooseParent() }.controlSize(.large)
                    Button { session.chooseFolder() } label: { Label("添加仓库", systemImage: "plus") }.buttonStyle(PrimaryButton())
                }
            }
            if session.projects.isEmpty {
                welcome
            } else {
                let items = filtered
                filters
                table(items)
                actionBar(items)
            }
        }.padding(.horizontal, 26).padding(.top, 38).padding(.bottom, 22)
    }

    private var welcome: some View {
        VStack(spacing: 15) {
            Spacer()
            ZStack {
                RoundedRectangle(cornerRadius: 27).fill(indigo.opacity(0.10)).frame(width: 108, height: 98)
                Image(systemName: "folder.fill").font(.system(size: 61)).foregroundStyle(indigo.gradient)
                Image(systemName: "arrow.triangle.branch").font(.system(size: 24, weight: .semibold)).foregroundStyle(.white).offset(y: 5)
            }.padding(.bottom, 9)
            Text("添加你的第一个仓库").font(.system(size: 23, weight: .semibold))
            Text("为每个仓库设定常用账号，也可以随时临时换号。\n切换后，照常在 IDEA、VS Code 或终端提交和推送。")
                .font(.system(size: 14)).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(5)
            HStack(spacing: 12) {
                Button { session.chooseFolder() } label: { Label("添加仓库", systemImage: "plus") }.buttonStyle(PrimaryButton())
                Button("扫描目录…") { session.chooseParent() }.controlSize(.large)
            }.padding(.vertical, 8)
            Text("也可将一个或多个仓库文件夹拖到这里").font(.callout).foregroundStyle(.secondary)
            Spacer()
            Spacer().frame(height: 10)
        }.frame(maxWidth: .infinity)
    }

    private var filters: some View {
        HStack(spacing: 10) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索仓库、路径、主机或账号", text: $query).textFieldStyle(.plain)
                if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain) }
            }.padding(10).background(.background, in: RoundedRectangle(cornerRadius: 9))
            Picker("分组", selection: $group) {
                Text("全部分组").tag(nil as String?)
                ForEach(Set(session.projects.map(\.group)).sorted(), id: \.self) { group in
                    Text(group.isEmpty ? "未分组" : group).tag(Optional(group))
                }
            }.labelsHidden().frame(width: 126)
            Picker("状态", selection: $filter) {
                Text("全部状态").tag(0)
                Text("待处理").tag(1)
                Text("临时使用").tag(2)
                Text("未设常用").tag(3)
            }.labelsHidden().frame(width: 115)
        }.controlSize(.large)
        .onChange(of: session.projects.map(\.group)) { _, groups in
            if let group, !groups.contains(group) { self.group = nil }
        }
    }

    private func table(_ items: [Project]) -> some View {
        let ids = Set(items.map(\.id))
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Toggle("全选", isOn: Binding(get: { !ids.isEmpty && ids.isSubset(of: session.checked) },
                    set: { if $0 { session.checked.formUnion(ids) } else { session.checked.subtract(ids) } }))
                    .labelsHidden().disabled(ids.isEmpty)
                Text("仓库 / 路径").frame(maxWidth: .infinity, alignment: .leading)
                Text("常用账号").frame(width: 110, alignment: .leading)
                Text("当前账号").frame(width: 110, alignment: .leading)
                Text("配置状态").frame(width: 91)
                Color.clear.frame(width: 18, height: 1)
            }.font(.callout).foregroundStyle(.secondary).padding(.horizontal, 14).frame(height: 41)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(items) { p in
                        row(p)
                        Divider()
                    }
                    if items.isEmpty { Text("没有符合条件的仓库").foregroundStyle(.secondary).padding(38) }
                }
            }
        }.toggleStyle(.checkbox)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.08)))
    }

    private func row(_ p: Project) -> some View {
        let s = session.states[p.id]
        let status = s.map { session.library.status(p, $0) }
        return HStack(spacing: 12) {
            Toggle("选择 " + p.root.path, isOn: Binding(get: { session.checked.contains(p.id) },
                set: { if $0 { session.checked.insert(p.id) } else { session.checked.remove(p.id) } })).labelsHidden()
            Button { session.focus(p.id) } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(p.root.lastPathComponent).font(.system(size: 14, weight: .semibold))
                            if !p.group.isEmpty { Text(p.group).font(.caption).foregroundStyle(indigo) }
                        }
                        Text(p.root.path).truncationMode(.head).font(.callout).foregroundStyle(.secondary)
                        if let s { Text(s.target).font(.caption).foregroundStyle(.secondary).truncationMode(.middle) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Text(session.library.account(p.preferredID)?.label ?? "未指定").frame(width: 110, alignment: .leading)
                    Text(status?.match?.label ?? s?.email.nonEmpty ?? "未匹配").frame(width: 110, alignment: .leading)
                    Group {
                        if let status { StatusTag(status) }
                        else { StatusTag(session.failures[p.id] == nil ? "未读取" : "无法读取", .orange) }
                    }.frame(width: 91)
                    Image(systemName: "chevron.right").foregroundStyle(.secondary).frame(width: 18)
                }.frame(height: 76).contentShape(Rectangle())
            }.buttonStyle(.plain).help(p.root.path + "\n" + (s?.target ?? session.failures[p.id] ?? ""))
        }
        .lineLimit(1).padding(.horizontal, 14).background(session.checked.contains(p.id) ? indigo.opacity(0.06) : .clear)
        .contextMenu { ProjectMenu(session: session, p: p) }
    }

    private func actionBar(_ items: [Project]) -> some View {
        let ids = items.map(\.id).filter { session.checked.contains($0) }
        return HStack {
            Text("共 \(items.count) 个仓库  ·  已选 \(ids.count) 个").foregroundStyle(.secondary)
            Spacer()
            Button("设置分组…") { session.panel = .group(ids) }.disabled(ids.isEmpty)
            Button(ids.isEmpty ? "预览推荐账号…" : "批量设置常用账号…") {
                session.panel = .batch(ids.isEmpty ? items.map(\.id) : ids, nil)
            }.disabled(items.isEmpty || session.accounts.isEmpty)
        }
    }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
