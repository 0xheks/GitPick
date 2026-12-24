import Foundation

@main enum IDEASettingsTests {
    static func main() throws {
        for name in ["IntelliJIdea2026.2", "IdeaIC2024.3", "GoLand2026.3", "GoLand2025.1.2", "WebStorm2026.2"] {
            precondition(IDEASettings.isSelector(name), name)
        }
        for name in ["AndroidStudio2026.2", "GoLand", "GoLand2026", "GoLand2026.3-backup", "WebStorm2026.2/options",
                     "../GoLand2026.3", "IntelliJIdea", "IntelliJIdea2026.2-backup",
                     "IntelliJIdea2026.2/options", "../IntelliJIdea2026.2"] {
            precondition(!IDEASettings.isSelector(name), name)
        }

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("gitpick-idea-\(UUID())", isDirectory: true)
        let directory = root.appendingPathComponent("IntelliJIdea2026.2")
        let options = directory.appendingPathComponent("options")
        let file = options.appendingPathComponent("git.xml")
        let settings = IDEASettings(directory: directory)
        try fm.createDirectory(at: options, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let component = "/application/component[@name='Git.Application.Settings']"
        let flag = "option[@name='USE_CREDENTIAL_HELPER']"
        let off = #"<option name="USE_CREDENTIAL_HELPER" value="false"/>"#
        func backups() throws -> Set<URL> {
            Set(try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "bak" })
        }
        func xml(_ fields: String) -> String {
            #"<application><component name="Git.Application.Settings">\#(fields)</component></application>"#
        }
        func enableAndCheck() throws -> XMLDocument {
            precondition(settings.status() == .disabled)
            let original = try? Data(contentsOf: file)
            let before = try backups()
            try settings.enable()
            precondition(settings.status() == .enabled)
            let after = try backups()
            let created = after.subtracting(before)
            if let original {
                precondition(created.count == 1)
                let saved = try Data(contentsOf: created.first!)
                precondition(saved == original, "备份应保留完整的原始配置")
            } else {
                precondition(created.isEmpty)
            }
            let data = try Data(contentsOf: file)
            let doc = try XMLDocument(data: data)
            let components = try doc.nodes(forXPath: component)
            let flags = try doc.nodes(forXPath: "\(component)/\(flag)")
            let values = try doc.nodes(forXPath: "\(component)/\(flag)/@value")
            precondition(components.count == 1 && flags.count == 1 && values.first?.stringValue == "true")
            try settings.enable()
            let repeated = try Data(contentsOf: file)
            precondition(data == repeated, "重复开启不应产生新内容")
            let final = try backups()
            precondition(final == after, "重复开启不应再次备份")
            return doc
        }
        func rejectChange() throws {
            let original = try Data(contentsOf: file)
            do {
                try settings.enable()
                preconditionFailure("应阻止写入 IDEA 配置")
            } catch {}
            let after = try Data(contentsOf: file)
            precondition(after == original, "拒绝写入时应保留原始配置")
        }

        precondition(settings.status() == .disabled)
        precondition(!fm.fileExists(atPath: file.path), "检测不应创建配置文件")
        _ = try enableAndCheck()
        for existing in ["<application/>", xml(""), xml(off),
                         #"<application><component name="Other"><option name="USE_CREDENTIAL_HELPER" value="true"/></component></application>"#] {
            try Data(existing.utf8).write(to: file)
            _ = try enableAndCheck()
        }

        let mixed = """
        <application>
          <component name="Other"><option name="USE_CREDENTIAL_HELPER" value="false"/></component>
          <component name="Git.Application.Settings">
            <option name="myPathToGit" value="/tools/a &amp; b/git"/>
            <option value="false" name="USE_CREDENTIAL_HELPER" />
          </component>
        </application>
        """
        try Data(mixed.utf8).write(to: file)
        let doc = try enableAndCheck()
        let other = try doc.nodes(forXPath: "/application/component[@name='Other']/\(flag)/@value")
        let path = try doc.nodes(forXPath: "\(component)/option[@name='myPathToGit']/@value")
        precondition(other.first?.stringValue == "false" && path.first?.stringValue == "/tools/a & b/git")

        for invalid in ["<application>", "<project/>", "<!DOCTYPE application><application/>", xml(off + off),
                        xml(#"<option name="USE_CREDENTIAL_HELPER" value="maybe"/>"#),
                        xml(#"<option name="USE_CREDENTIAL_HELPER"/>"#),
                        #"<application><component name="Git.Application.Settings"/><component name="Git.Application.Settings"/></application>"#] {
            try Data(invalid.utf8).write(to: file)
            guard case .unknown = settings.status() else { preconditionFailure("应报告无法确认的设置 \(invalid)") }
            try rejectChange()
        }

        try Data(xml(off).utf8).write(to: file)
        for (name, contents) in [("idea.properties", "idea.config.path=/custom"),
                                 ("idea.vmoptions", "-Didea.paths.selector=Custom")] {
            let override = directory.appendingPathComponent(name)
            try Data(contents.utf8).write(to: override)
            guard case .unknown = settings.status() else { preconditionFailure("自定义路径应提示手动核对") }
            try rejectChange()
            try fm.removeItem(at: override)
        }
        let lock = directory.appendingPathComponent(".lock")
        try Data(String(ProcessInfo.processInfo.processIdentifier).utf8).write(to: lock)
        try rejectChange()
        try fm.removeItem(at: lock)
        let target = root.appendingPathComponent("external.xml")
        try fm.moveItem(at: file, to: target)
        try fm.createSymbolicLink(at: file, withDestinationURL: target)
        try rejectChange()
        let type = try fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType
        precondition(type == .typeSymbolicLink)
        try fm.removeItem(at: file)
        try fm.createSymbolicLink(at: file, withDestinationURL: root.appendingPathComponent("missing.xml"))
        do {
            try settings.enable()
            preconditionFailure("应拒绝悬空符号链接")
        } catch {}
        precondition(!fm.fileExists(atPath: file.path))

        // Switching the option off is the same guarded write in the other direction.
        let reverse = IDEASettings(directory: root.appendingPathComponent("IdeaIC2024.3"))
        try fm.createDirectory(at: reverse.options, withIntermediateDirectories: true)
        try reverse.disable()
        precondition(reverse.status() == .disabled && !fm.fileExists(atPath: reverse.file.path), "未开启时关闭不应创建文件")
        let enabled = xml(#"<option name="myPathToGit" value="/tools/git"/><option name="USE_CREDENTIAL_HELPER" value="true"/>"#)
        try Data(enabled.utf8).write(to: reverse.file)
        precondition(reverse.status() == .enabled)
        try reverse.disable()
        precondition(reverse.status() == .disabled)
        let switched = try XMLDocument(data: Data(contentsOf: reverse.file))
        let kept = try switched.nodes(forXPath: "\(component)/option[@name='myPathToGit']/@value").first?.stringValue
        let value = try switched.nodes(forXPath: "\(component)/\(flag)/@value").first?.stringValue
        precondition(value == "false" && kept == "/tools/git")
        let copies = try fm.contentsOfDirectory(at: reverse.directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "bak" }
        let preserved = try copies.first.map { try Data(contentsOf: $0) }
        precondition(copies.count == 1 && preserved == Data(enabled.utf8), "关闭前应备份原始配置")
        try reverse.enable()
        let running = reverse.directory.appendingPathComponent(".lock")
        try Data("1".utf8).write(to: running)
        do {
            try reverse.disable()
            preconditionFailure("IDE 运行时不应写入配置")
        } catch {}
        try fm.removeItem(at: running)
        precondition(reverse.status() == .enabled)

        // GoLand and WebStorm keep the same option in the same file of their own settings directory.
        for (name, vmoptions) in [("GoLand2026.3", "goland.vmoptions"), ("WebStorm2026.2", "webstorm.vmoptions")] {
            let other = IDEASettings(directory: root.appendingPathComponent(name))
            try fm.createDirectory(at: other.options, withIntermediateDirectories: true)
            // Each product reads its own JVM options file, which can redirect the configuration elsewhere.
            let override = other.directory.appendingPathComponent(vmoptions)
            try Data("-Didea.config.path=/custom".utf8).write(to: override)
            guard case .unknown = other.status() else { preconditionFailure("\(name) 的自定义路径应提示手动核对") }
            do {
                try other.enable()
                preconditionFailure("应阻止写入 \(name) 配置")
            } catch {}
            precondition(!fm.fileExists(atPath: other.file.path), name)
            try fm.removeItem(at: override)

            precondition(other.status() == .disabled, name)
            try other.enable()
            precondition(other.status() == .enabled, name)
            let saved = try XMLDocument(data: Data(contentsOf: other.file))
            let value = try saved.nodes(forXPath: "\(component)/\(flag)/@value").first?.stringValue
            precondition(value == "true", name)
        }
        print("IDEA 凭据助手检测、配置保留、异常输入和运行锁测试通过")
    }
}
