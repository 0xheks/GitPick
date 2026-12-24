import SwiftUI

/// One switch per installed IDE, covering all its versions. Off is a valid choice, so this page never nags.
struct IDEPage: View {
    @EnvironmentObject private var helper: IDEAHelper

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text("IDE 设置").font(.system(size: 24, weight: .bold))
                    Text("使用 HTTPS 托管时，JetBrains IDE 需要开启 Use credential helper，否则在 IDE 中推送可能失败。")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button { helper.refresh() } label: { Label("重新检测", systemImage: "arrow.clockwise") }
                    .controlSize(.large)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 0) {
                        Label("Use credential helper · \(helper.groups.count)", systemImage: "switch.2")
                            .font(.headline).padding(.bottom, 12)
                        if helper.groups.isEmpty {
                            Text("未找到已安装的 JetBrains IDE。")
                                .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 24)
                        }
                        ForEach(helper.groups) { group in
                            Divider()
                            row(group)
                        }
                    }.card()
                    VStack(alignment: .leading, spacing: 7) {
                        Text("说明").font(.headline)
                        Text("每个开关写入该 IDE 在本机所有版本的配置，包括旧版本留下的，影响它打开的所有项目，下次启动 IDE 时生效。IDE 运行中时会等它正常退出后再写入，期间请保持 GitPick 运行，把开关拨回原位即可取消。Android Studio 等未列出的 IDE 请在 Settings → Version Control → Git 中手动勾选。VS Code 和终端使用系统 Git，无需设置。")
                            .foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                    }.padding(.horizontal, 4)
                }
            }
        }
        .padding(.horizontal, 26).padding(.top, 38).padding(.bottom, 20)
        .onAppear { helper.refresh() }
    }

    private func row(_ group: IDEAHelper.Group) -> some View {
        let name = group.product
        let usable = !group.switchable.isEmpty
        let waiting = group.items.compactMap { helper.pending[$0.id] }.first
        let unreadable = group.items.filter { !$0.known && !$0.missing }
        let status: String
        var color = Color.secondary
        if !usable {
            if case .unknown(let reason) = unreadable.first?.status {
                status = "无法确认 · " + reason + " 请在 \(name) 的 Settings → Version Control → Git 中检查。"
            } else {
                status = "找不到配置目录，请先启动一次 \(name)。"
            }
            color = .orange
        } else if let waiting {
            status = "等待 \(name) 退出后" + (waiting ? "开启" : "关闭")
            color = indigo
        } else {
            let on = group.switchable.filter { $0.status == .enabled }.count
            let saved = on == group.switchable.count ? "已开启" : on == 0 ? "未开启" : "部分版本未开启"
            status = group.switchable.contains(where: \.inUse) ? saved + " · \(name) 正在运行，显示的是已保存的配置" : saved
        }
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(name).fontWeight(.medium)
                Text(status).font(.callout).foregroundStyle(color)
                if usable {
                    ForEach(unreadable) { item in
                        if case .unknown(let reason) = item.status {
                            Text("\(item.installation.version) 无法确认 · " + reason).font(.callout).foregroundStyle(.orange)
                        }
                    }
                    if group.items.contains(where: \.missing) {
                        Text("已安装的新版本尚未启动过，启动后会自动重新检测。").font(.callout).foregroundStyle(.secondary)
                    }
                }
                ForEach(group.items) { item in
                    if let message = helper.messages[item.id] {
                        Text(message).font(.callout).foregroundStyle(.red)
                    }
                }
            }.fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            Toggle(name + " Use credential helper", isOn: Binding(
                get: { helper.isOn(group) },
                set: { helper.set(group, enabled: $0) }
            )).labelsHidden().toggleStyle(.switch).disabled(!usable)
        }
        .padding(.vertical, 12)
        .help(group.items.map { $0.installation.settings.file.path }.joined(separator: "\n"))
    }
}

/// A single line on a managed repository, however many IDEs are installed.
struct IDENotice: View {
    @EnvironmentObject private var helper: IDEAHelper
    let open: () -> Void

    var body: some View {
        let unconfirmed = helper.groups.filter { !$0.enabled }
        if !unconfirmed.isEmpty {
            HStack(spacing: 10) {
                Image(systemName: "info.circle").foregroundStyle(indigo)
                Text(unconfirmed.map(\.product).joined(separator: "、") + " 未确认开启凭据助手，在其中推送托管仓库可能失败。")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("IDE 设置", action: open)
            }
            .font(.callout).padding(10)
            .background(indigo.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}
