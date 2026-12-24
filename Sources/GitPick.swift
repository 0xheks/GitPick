import SwiftUI

@main
struct GitPick: App {
    @StateObject private var session = Session()
    @StateObject private var idea = IDEAHelper()

    var body: some Scene {
        Window("GitPick", id: "main") {
            MainView(session: session)
                .environmentObject(idea)
                .onAppear { session.start() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    idea.refresh()
                    session.activated()
                }
                .onChange(of: session.busy) { _, busy in
                    if !busy { idea.refresh() }
                }
                .onChange(of: idea.confirmation) { _, text in
                    if let text { session.notice = text }
                }
        }
        .defaultSize(width: 1070, height: 730)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("添加仓库…") { session.chooseFolder() }.keyboardShortcut("o").disabled(session.busy)
                Button("扫描目录…") { session.chooseParent() }.keyboardShortcut("o", modifiers: [.command, .shift]).disabled(session.busy)
                Button("添加账号…") { session.newAccount() }.keyboardShortcut("n").disabled(session.busy)
                Button("刷新配置") { session.refresh() }.keyboardShortcut("r").disabled(session.busy)
            }
            CommandMenu("账号") { SwitchActions(session: session) }
            CommandGroup(replacing: .help) { Button("GitPick 使用说明") { session.showHelp = true } }
        }
        MenuBarExtra {
            QuickMenu(session: session, idea: idea)
        } label: {
            if session.error != nil || session.status?.kind == .warning {
                Label("GitPick", systemImage: "exclamationmark.triangle")
            } else if let current = session.current {
                Text("Git · \(String(current.label.prefix(8)))")
            } else {
                Label("GitPick", systemImage: "arrow.triangle.branch")
            }
        }
    }
}

private struct QuickMenu: View {
    @ObservedObject var session: Session
    @ObservedObject var idea: IDEAHelper
    @Environment(\.openWindow) private var openWindow

    private func showWindow() {
        openWindow(id: "main")
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some View {
        if session.error != nil {
            Button("打开 GitPick 查看错误") { showWindow() }
            Divider()
        }
        SwitchActions(session: session)
        if !idea.pending.isEmpty || (session.repo?.httpsBinding != nil && idea.groups.contains { !$0.enabled }) {
            Button(idea.pending.isEmpty ? "IDE 设置…" : "IDE 设置等待生效…") {
                showWindow()
                session.page = .ides
            }.disabled(session.busy || session.panel != nil || session.editor != nil || session.showHelp)
        }
        Divider()
        if !session.projects.isEmpty {
            Menu("最近仓库") {
                ForEach(session.projects.prefix(10)) { p in
                    Button(p.root.path) { session.focus(p.id) }.disabled(session.busy || session.panel != nil || session.editor != nil)
                }
            }
            Button("刷新配置") { session.refresh() }.disabled(session.busy || session.panel != nil || session.editor != nil)
        }
        Button("打开 GitPick") { showWindow() }
        Button("退出 GitPick") { NSApplication.shared.terminate(nil) }.disabled(session.busy)
    }
}

private struct SwitchActions: View {
    @ObservedObject var session: Session
    var body: some View {
        if let repo = session.repo, let p = session.project {
            Text(p.root.path)
            Text(repo.target)
            Text(session.status?.title ?? "未检查")
            if repo.sharedWarning != nil || session.status?.kind == .warning {
                Text("请在主窗口核对后切换")
            } else {
                let profiles = session.choices.filter { repo.issue(for: $0) == nil }
                Divider()
                if profiles.isEmpty { Text("还没有可用账号") }
                ForEach(profiles) { a in
                    Button {
                        session.apply(a)
                    } label: {
                        let mode = repo.transport == .https ? (a.resolved(for: repo)?.credential != nil ? "  ·  托管" : "  ·  系统凭据") : ""
                        let label = a.label + mode + (a.id == p.preferredID ? "  ·  常用" : "  ·  " + a.email)
                        if repo.matches(a) { Label(label, systemImage: "checkmark") }
                        else { Text(label) }
                    }.disabled(blocked || repo.matches(a))
                }
                if let id = p.preferredID, id != session.current?.id {
                    let releases = repo.httpsBinding != nil && session.library.account(id)?.resolved(for: repo)?.credential == nil
                    Button(releases ? "恢复常用账号并退出托管" : "恢复常用账号") { session.perform(.preferred) }
                        .keyboardShortcut("p", modifiers: [.command, .shift]).disabled(blocked)
                }
                if p.history.first?.after == GitSnapshot(repo), p.lastApplied == GitSnapshot(repo) {
                    let releases = repo.httpsBinding != nil && p.history.first?.before.httpsBinding == nil
                    Button(releases ? "撤销上次切换并退出托管" : "撤销上次切换") { session.undo() }
                        .keyboardShortcut("z", modifiers: [.command, .option]).disabled(blocked)
                }
            }
        } else {
            Text(session.project == nil ? "请先添加 Git 仓库" : "请在主窗口检查仓库路径")
        }
    }
    private var blocked: Bool { session.busy || session.editor != nil || session.panel != nil || session.showHelp || session.error != nil }
}
