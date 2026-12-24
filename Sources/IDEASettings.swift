import Foundation
import Darwin

/// JetBrains IDEs share one Git plugin, so each product keeps the same option in its own settings directory.
struct IDEAProduct: Hashable {
    /// Shown to the user.
    let name: String
    /// productCode in the bundle's product-info.json.
    let code: String
    /// Prefix of the settings directory. The version follows it, as in GoLand2026.3.
    let selector: String
    /// JVM options file inside that directory. It can point the IDE at another configuration.
    let vmoptions: String
    let bundleID: String

    private init(_ name: String, _ code: String, _ selector: String, _ vmoptions: String, _ bundleID: String) {
        self.name = name
        self.code = code
        self.selector = selector
        self.vmoptions = vmoptions
        self.bundleID = bundleID
    }

    /// The IDEs of the JetBrains All Products Pack and the free editions of two of them.
    /// Only IDEA, GoLand and WebStorm were checked against real installations.
    static let supported = [
        IDEAProduct("IDEA", "IU", "IntelliJIdea", "idea.vmoptions", "com.jetbrains.intellij"),
        IDEAProduct("IDEA Community", "IC", "IdeaIC", "idea.vmoptions", "com.jetbrains.intellij.ce"),
        IDEAProduct("PyCharm", "PY", "PyCharm", "pycharm.vmoptions", "com.jetbrains.pycharm"),
        IDEAProduct("PyCharm Community", "PC", "PyCharmCE", "pycharm.vmoptions", "com.jetbrains.pycharm.ce"),
        IDEAProduct("WebStorm", "WS", "WebStorm", "webstorm.vmoptions", "com.jetbrains.WebStorm"),
        IDEAProduct("PhpStorm", "PS", "PhpStorm", "phpstorm.vmoptions", "com.jetbrains.PhpStorm"),
        IDEAProduct("GoLand", "GO", "GoLand", "goland.vmoptions", "com.jetbrains.goland"),
        IDEAProduct("CLion", "CL", "CLion", "clion.vmoptions", "com.jetbrains.CLion"),
        IDEAProduct("Rider", "RD", "Rider", "rider.vmoptions", "com.jetbrains.rider"),
        IDEAProduct("RubyMine", "RM", "RubyMine", "rubymine.vmoptions", "com.jetbrains.rubymine"),
        IDEAProduct("DataGrip", "DB", "DataGrip", "datagrip.vmoptions", "com.jetbrains.datagrip"),
        IDEAProduct("DataSpell", "DS", "DataSpell", "dataspell.vmoptions", "com.jetbrains.dataspell"),
        IDEAProduct("RustRover", "RR", "RustRover", "rustrover.vmoptions", "com.jetbrains.rustrover")
    ]

    static func match(_ directory: String) -> (product: IDEAProduct, version: String)? {
        for product in supported where directory.hasPrefix(product.selector) {
            let version = String(directory.dropFirst(product.selector.count))
            if version.range(of: #"^20[0-9]{2}\.[0-9]+(?:\.\d+)?(?:EAP)?\z"#, options: .regularExpression) != nil {
                return (product, version)
            }
        }
        return nil
    }
}

/// IntelliJ's GitVcsApplicationSettings is per IDE configuration, not per repository.
struct IDEASettings: Equatable {
    enum Status: Equatable {
        case enabled, disabled, unknown(String)
    }

    private struct Issue: LocalizedError {
        let text: String
        init(_ text: String) { self.text = text }
        var errorDescription: String? { text }
    }

    let directory: URL
    var options: URL { directory.appendingPathComponent("options", isDirectory: true) }
    var file: URL { options.appendingPathComponent("git.xml") }
    var isLocked: Bool {
        var info = stat()
        return lstat(directory.appendingPathComponent(".lock").path, &info) == 0 || errno != ENOENT
    }

    static func isSelector(_ name: String) -> Bool { IDEAProduct.match(name) != nil }

    func status() -> Status {
        do { return try Self.parse(snapshot()).enabled ? .enabled : .disabled }
        catch { return .unknown(error.localizedDescription) }
    }

    private func snapshot() throws -> Data? {
        guard let product = IDEAProduct.match(directory.lastPathComponent)?.product else {
            throw Issue("无法识别 IDE 版本。")
        }
        for folder in [directory, options] {
            var info = stat()
            guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                throw Issue("找不到标准配置目录或目录为符号链接，请先启动一次该 IDE。")
            }
        }
        for name in ["idea.properties", product.vmoptions] {
            if let data = try read(directory.appendingPathComponent(name)) {
                guard let contents = String(data: data, encoding: .utf8),
                      !contents.split(whereSeparator: \.isNewline).contains(where: {
                          let line = $0.trimmingCharacters(in: .whitespaces)
                          return !line.hasPrefix("#") && (line.contains("idea.config.path") || line.contains("idea.paths.selector"))
                      }) else { throw Issue("检测到自定义配置，请在 IDE 中手动核对。") }
            }
        }
        return try read(file)
    }

    private func read(_ url: URL) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw Issue("无法安全读取 " + url.lastPathComponent + "，请检查权限或符号链接。") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size <= 2_097_152 else { throw Issue("IDE 配置文件类型或大小异常。") }
        return try handle.readToEnd() ?? Data()
    }

    private static let component = "Git.Application.Settings"
    private static let key = "USE_CREDENTIAL_HELPER"

    private struct Parsed {
        let document: XMLDocument
        let option: XMLElement
        var enabled: Bool { option.attribute(forName: "value")?.stringValue == "true" }
    }

    /// Missing options inherit the plugin's default false. An unreadable file never does.
    private static func parse(_ original: Data?) throws -> Parsed {
        let data = original ?? Data("<application/>".utf8)
        let invalid = Issue("git.xml 格式异常或有重复设置，请在 IDE 中核对。")
        guard let xml = String(data: data, encoding: .utf8), !xml.contains("\0"),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { throw invalid }
        let validator = XMLParser(data: data)
        validator.shouldResolveExternalEntities = false
        guard validator.parse(), validator.parserError == nil else { throw invalid }
        let document = try XMLDocument(data: data, options: [.nodePreserveAll, .nodeLoadExternalEntitiesNever])
        guard let root = document.rootElement(), root.name == "application", root.uri == nil else { throw invalid }

        func findOrAdd(_ type: String, name: String, to parent: XMLElement) throws -> XMLElement {
            let matches = parent.elements(forName: type).filter { $0.attribute(forName: "name")?.stringValue == name }
            guard matches.count <= 1 else { throw invalid }
            if let existing = matches.first { return existing }
            let child = XMLElement(name: type)
            child.setAttributesWith(["name": name])
            parent.addChild(child)
            return child
        }
        let settings = try findOrAdd("component", name: component, to: root)
        let new = !settings.elements(forName: "option").contains { $0.attribute(forName: "name")?.stringValue == key }
        let option = try findOrAdd("option", name: key, to: settings)
        if new { option.setAttributesWith(["name": key, "value": "false"]) }
        guard let value = option.attribute(forName: "value")?.stringValue,
              value == "true" || value == "false", (option.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !(option.children ?? []).contains(where: { $0.kind == .element }) else { throw invalid }
        return Parsed(document: document, option: option)
    }

    func enable() throws { try write(true) }
    func disable() throws { try write(false) }

    private func write(_ enabled: Bool) throws {
        guard !isLocked else { throw Issue("IDE 正在使用配置，请退出后再试。") }
        let original = try snapshot()
        let parsed = try Self.parse(original)
        guard parsed.enabled != enabled else { return }
        parsed.option.attribute(forName: "value")?.stringValue = enabled ? "true" : "false"
        let output = parsed.document.xmlData(options: [.nodePreserveAll, .nodeCompactEmptyElement])
        guard try Self.parse(output).enabled == enabled else { throw Issue("无法生成可用的 IDE 配置。") }

        // Stage on the same volume. Recheck both the IDE lock and the file before replacing it.
        let id = UUID().uuidString
        let temp = options.appendingPathComponent(".gitpick-" + id)
        let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Issue("无法写入 IDE 配置目录，请检查权限。") }
        defer { unlink(temp.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: output)
        try handle.synchronize()
        try handle.close()
        if let original {
            let backup = directory.appendingPathComponent("git.xml.gitpick-" + id + ".bak")
            let backupFD = open(backup.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            guard backupFD >= 0 else { throw Issue("无法备份 git.xml，操作已取消。") }
            let copy = FileHandle(fileDescriptor: backupFD, closeOnDealloc: true)
            try copy.write(contentsOf: original)
            try copy.synchronize()
            try copy.close()
        }
        guard try snapshot() == original, !isLocked else { throw Issue("IDE 配置正在变化，请重新检测。") }
        let result = original == nil ? renamex_np(temp.path, file.path, UInt32(RENAME_EXCL)) : rename(temp.path, file.path)
        guard result == 0 else { throw Issue("未能保存 git.xml，请重新检测。") }
        guard status() == (enabled ? .enabled : .disabled) else { throw Issue("未能确认设置已生效，请在 IDE 中核对。") }
    }
}
