import Foundation

@main enum KeyToolsTests {
    static func main() throws {
        let fm = FileManager.default
        let folder = URL(fileURLWithPath: "/private/tmp/gitpick-keys-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }

        let destination = folder.appendingPathComponent("测试 key")
        let pub = destination.appendingPathExtension("pub")
        expectFailure { try KeyTools.generate(at: pub.path, passphrase: "") }
        expectFailure { try KeyTools.generate(at: destination.path, passphrase: "invalid\npassphrase") }
        expectFailure { try KeyTools.generate(at: destination.path, passphrase: String(repeating: "a", count: 513)) }
        try KeyTools.generate(at: destination.path, passphrase: "temporary test passphrase")
        let attrs = try fm.attributesOfItem(atPath: destination.path)
        precondition((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let key = try KeyTools.publicKey(for: destination.path)
        precondition(key.fingerprint.hasPrefix("SHA256:"))
        precondition(key.text.hasPrefix("ssh-ed25519 ") && key.text.split(separator: " ").count == 2)
        expectFailure { _ = try KeyTools.publicKey(for: pub.path) }

        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        check.arguments = ["-y", "-P", "", "-f", destination.path]
        check.standardInput = FileHandle.nullDevice
        check.standardOutput = FileHandle.nullDevice
        check.standardError = FileHandle.nullDevice
        try check.run()
        check.waitUntilExit()
        precondition(check.terminationStatus != 0, "生成的私钥应受口令保护")

        let original = try Data(contentsOf: destination)
        expectFailure { try KeyTools.generate(at: destination.path, passphrase: "") }
        let preserved = try Data(contentsOf: destination)
        precondition(original == preserved, "不能覆盖已存在的密钥")
        try fm.removeItem(at: destination)
        expectFailure { try KeyTools.generate(at: destination.path, passphrase: "") }
        precondition(!fm.fileExists(atPath: destination.path))
        try "-----BEGIN OPENSSH PRIVATE KEY-----".write(to: pub, atomically: true, encoding: .utf8)
        expectFailure { _ = try KeyTools.publicKey(for: destination.path) }
        try (key.text + "\n" + key.text).write(to: pub, atomically: true, encoding: .utf8)
        expectFailure { _ = try KeyTools.publicKey(for: destination.path) }
        try (key.text + " " + String(repeating: "a", count: 8192)).write(to: pub, atomically: true, encoding: .utf8)
        expectFailure { _ = try KeyTools.publicKey(for: destination.path) }
        try fm.removeItem(at: pub)
        try fm.createSymbolicLink(at: pub, withDestinationURL: destination)
        expectFailure { _ = try KeyTools.publicKey(for: destination.path) }
        expectFailure { try KeyTools.generate(at: destination.path, passphrase: "") }
        precondition(!fm.fileExists(atPath: destination.path))
        try fm.removeItem(at: pub)
        try KeyTools.generate(at: destination.path, passphrase: "")
        let files = try fm.contentsOfDirectory(atPath: folder.path)
        precondition(Set(files) == Set([destination.lastPathComponent, pub.lastPathComponent]))
        try checkURL()
        print("KeyTools 临时密钥测试通过")
    }

    static func expectFailure(_ block: () throws -> Void) {
        do { try block(); fatalError("应拒绝无效输入") } catch {}
    }

    static func checkURL() throws {
        precondition(KeyTools.pageURL("https://git.example.test:8443/settings/ssh") != nil)
        precondition(KeyTools.defaultPage(for: "git.example.test:2222") == nil)
        for invalid in ["http://example.test", "https://test@example.test", "https://example.test/a?k=token",
                        "https://example.test/#fragment", "file:///tmp/file"] {
            precondition(KeyTools.pageURL(invalid) == nil)
        }
    }
}
