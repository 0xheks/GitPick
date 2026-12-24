import Foundation

@main
enum IDEAHelperTests {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("idea-helper-\(UUID())")
        defer { try? fm.removeItem(at: base) }

        // The product and the version shown to the user come from the settings directory alone.
        for (directory, product, version) in [("IntelliJIdea2026.2", "IDEA", "2026.2"), ("IdeaIC2024.3", "IDEA Community", "2024.3"),
                                              ("GoLand2026.3", "GoLand", "2026.3"), ("WebStorm2026.2", "WebStorm", "2026.2")] {
            let settings = IDEASettings(directory: base.appendingPathComponent(directory))
            let named = IDEAInstallation(settings: settings, running: false)
            precondition(named.product == product && named.version == version, directory)
        }
        // The confirmation names the product that was changed, and no single version of it.
        let goland = IDEASettings(directory: base.appendingPathComponent("names/GoLand2026.3"))
        try fm.createDirectory(at: goland.options, withIntermediateDirectories: true)
        let single = IDEAHelper(discover: { [IDEAInstallation(settings: goland, running: false)] })
        single.set(single.items[0], enabled: true)
        let confirmed = single.confirmation ?? ""
        precondition(goland.status() == .enabled && confirmed.contains("GoLand") && !confirmed.contains("2026")
                     && !confirmed.contains("IDEA"), confirmed)

        // Discovery covers every version's settings of each installed IDE, and nothing else.
        func bundle(_ name: String, _ info: String) throws -> URL {
            let app = base.appendingPathComponent("apps/" + name, isDirectory: true)
            let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
            try fm.createDirectory(at: resources, withIntermediateDirectories: true)
            try Data(info.utf8).write(to: resources.appendingPathComponent("product-info.json"))
            return app
        }
        func info(_ code: String, _ directory: String) -> String {
            #"{"name":"Fixture","version":"1.0","productCode":"\#(code)","dataDirectoryName":"\#(directory)"}"#
        }
        let duplicate = try bundle("WebStorm copy.app", info("WS", "WebStorm2026.2"))
        let apps = [try bundle("IntelliJ IDEA.app", info("IU", "IntelliJIdea2026.2")),
                    try bundle("GoLand.app", info("GO", "GoLand2026.3")),
                    try bundle("WebStorm.app", info("WS", "WebStorm2026.2")), duplicate,
                    try bundle("Android Studio.app", info("AI", "AndroidStudio2026.2")),
                    try bundle("Disguised.app", info("AI", "GoLand2026.3")),
                    try bundle("Broken.app", "{"),
                    base.appendingPathComponent("apps/Missing.app", isDirectory: true)]
        let store = base.appendingPathComponent("JetBrains", isDirectory: true)
        // On disk: versions in use, earlier versions, an IDE that is not installed, and names that are not ours.
        for name in ["IntelliJIdea2026.2", "IntelliJIdea2025.1", "GoLand2026.2", "GoLand2025.3", "WebStorm2026.2",
                     "IdeaIC2024.3", "AndroidStudio2026.2", "GoLand2026.2-backup"] {
            try fm.createDirectory(at: store.appendingPathComponent(name + "/options"), withIntermediateDirectories: true)
        }
        let found = IDEAInstallation.resolve(apps, running: [duplicate], settings: store)
        precondition(found.map(\.id.lastPathComponent) == ["GoLand2026.3", "GoLand2026.2", "GoLand2025.3", "IntelliJIdea2026.2",
                                                           "IntelliJIdea2025.1", "WebStorm2026.2"],
                     "\(found.map(\.id.lastPathComponent))")
        precondition(found.map(\.installed) == [true, false, false, true, false, true])
        precondition(found.map(\.running) == [false, false, false, false, false, true])

        // One switch per IDE covers the settings of all its versions.
        let home = base.appendingPathComponent("groups")
        let current = IDEASettings(directory: home.appendingPathComponent("GoLand2026.2"))
        let earlier = IDEASettings(directory: home.appendingPathComponent("GoLand2025.3"))
        let stale = IDEASettings(directory: home.appendingPathComponent("GoLand2024.1"))
        let unstarted = IDEASettings(directory: home.appendingPathComponent("GoLand2026.3"))
        let storm = IDEASettings(directory: home.appendingPathComponent("WebStorm2026.2"))
        for settings in [current, earlier, stale, storm] {
            try fm.createDirectory(at: settings.options, withIntermediateDirectories: true)
        }
        try Data("<broken>".utf8).write(to: stale.file)
        var stormRunning = true
        let grouped = IDEAHelper(discover: {
            [IDEAInstallation(settings: unstarted, running: false, installed: true),
             IDEAInstallation(settings: current, running: false, installed: false),
             IDEAInstallation(settings: earlier, running: false, installed: false),
             IDEAInstallation(settings: stale, running: false, installed: false),
             IDEAInstallation(settings: storm, running: stormRunning, installed: true)]
        })
        precondition(grouped.groups.map(\.product) == ["GoLand", "WebStorm"])
        // Unreadable settings of an earlier version are left alone. A version that never started is reported.
        let go = grouped.groups[0]
        precondition(go.items.map(\.id.lastPathComponent) == ["GoLand2026.3", "GoLand2026.2", "GoLand2025.3"])
        precondition(go.items.map(\.missing) == [true, false, false] && !grouped.isOn(go))
        grouped.set(go, enabled: true)
        precondition(current.status() == .enabled && earlier.status() == .enabled && grouped.isOn(grouped.groups[0]))
        let untouched = try String(contentsOf: stale.file, encoding: .utf8)
        precondition(untouched == "<broken>" && !fm.fileExists(atPath: unstarted.directory.path))
        // A version switched off by hand makes the IDE read as off. Switching on again covers it.
        try earlier.disable()
        grouped.refresh()
        precondition(!grouped.isOn(grouped.groups[0]))
        grouped.set(grouped.groups[0], enabled: true)
        precondition(earlier.status() == .enabled)
        // A running IDE keeps its version waiting, while the switch already shows what was asked for.
        grouped.set(grouped.groups[1], enabled: true)
        precondition(storm.status() == .disabled && grouped.isOn(grouped.groups[1]) && grouped.pending == [storm.directory: true])
        stormRunning = false
        grouped.refresh()
        precondition(storm.status() == .enabled && grouped.pending.isEmpty)
        grouped.set(grouped.groups[0], enabled: false)
        precondition(current.status() == .disabled && earlier.status() == .disabled && !grouped.isOn(grouped.groups[0]))

        let a = IDEASettings(directory: base.appendingPathComponent("IntelliJIdea2026.2"))
        let b = IDEASettings(directory: base.appendingPathComponent("IdeaIC2024.3"))
        for settings in [a, b] {
            try fm.createDirectory(at: settings.options, withIntermediateDirectories: true)
        }
        var active = true
        var installed = true
        let helper = IDEAHelper(discover: {
            guard installed else { return [] }
            return [IDEAInstallation(settings: a, running: active), IDEAInstallation(settings: b, running: false)]
        })
        let first = helper.items[0]
        let second = helper.items[1]
        precondition(helper.items.count == 2 && first.inUse && !second.inUse)
        helper.set(first, enabled: true)
        precondition(helper.pending == [a.directory: true] && a.status() == .disabled)
        helper.set(first, enabled: false)
        active = false
        helper.refresh()
        precondition(helper.pending.isEmpty && a.status() == .disabled)

        active = true
        helper.set(first, enabled: true)
        helper.set(second, enabled: true)
        precondition(b.status() == .enabled && a.status() == .disabled)
        let lock = a.directory.appendingPathComponent(".lock")
        try Data("123".utf8).write(to: lock)
        active = false
        helper.refresh()
        precondition(helper.pending[a.directory] == true && !fm.fileExists(atPath: a.file.path))
        let content = #"<application><component name="Other" value="saved-on-exit"/></application>"#
        try Data(content.utf8).write(to: a.file)
        try fm.removeItem(at: lock)
        for _ in 0..<40 where !helper.pending.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        let saved = try String(contentsOf: a.file, encoding: .utf8)
        precondition(helper.pending.isEmpty && helper.items[0].status == .enabled && saved.contains("saved-on-exit"))

        // A setting changed manually while waiting must be respected without rewriting it.
        try fm.removeItem(at: a.file)
        active = true
        helper.set(first, enabled: true)
        try fm.copyItem(at: b.file, to: a.file)
        helper.refresh()
        precondition(helper.pending.isEmpty && helper.items[0].status == .enabled)

        try fm.removeItem(at: a.file)
        helper.set(first, enabled: true)
        installed = false
        helper.refresh()
        installed = true
        active = false
        helper.refresh()
        precondition(helper.pending.isEmpty && a.status() == .disabled)
        try Data("<broken>".utf8).write(to: a.file)
        helper.set(first, enabled: true)
        let unchanged = try String(contentsOf: a.file, encoding: .utf8)
        precondition(unchanged == "<broken>" && helper.pending.isEmpty)

        // Switching off follows the same rules: at once when the IDE is closed, after it exits otherwise.
        try fm.removeItem(at: a.file)
        try fm.copyItem(at: b.file, to: a.file)
        helper.refresh()
        precondition(helper.items[0].status == .enabled)
        helper.set(first, enabled: false)
        precondition(a.status() == .disabled && helper.pending.isEmpty)
        precondition(helper.confirmation?.contains("已关闭") == true, helper.confirmation ?? "")
        helper.set(first, enabled: true)
        precondition(a.status() == .enabled)
        active = true
        helper.set(first, enabled: false)
        precondition(helper.pending == [a.directory: false] && a.status() == .enabled)
        // Asking for the state it already has withdraws the pending change.
        helper.set(first, enabled: true)
        precondition(helper.pending.isEmpty && a.status() == .enabled)
        helper.set(first, enabled: false)
        active = false
        helper.refresh()
        precondition(helper.pending.isEmpty && a.status() == .disabled)
        print("IDEA 多版本选择、等待退出、取消、刷新和异常保护测试通过")
    }
}
