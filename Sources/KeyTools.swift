import Darwin
import Foundation

enum KeyTools {
    struct Issue: LocalizedError {
        private let text: String
        init(_ text: String) { self.text = text }
        var errorDescription: String? { text }
    }

    struct PublicKey: Equatable, Sendable {
        let text: String
        let fingerprint: String
    }

    static func defaultPage(for host: String) -> String? {
        switch host.lowercased() {
        case "github.com": return "https://github.com/settings/keys"
        case "gitee.com": return "https://gitee.com/profile/sshkeys"
        case "gitlab.com": return "https://gitlab.com/-/user_settings/ssh_keys"
        default: return nil
        }
    }

    static func pageURL(_ value: String) -> URL? {
        guard let parts = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https",
              parts.host?.isEmpty == false, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil else { return nil }
        return parts.url
    }

    // Only a single OpenSSH public key can be copied. Discard comments and never
    // invoke ssh-keygen with the private key path to obtain a fingerprint.
    static func publicKey(for privatePath: String) throws -> PublicKey {
        let path = (privatePath as NSString).expandingTildeInPath
        guard path.hasPrefix("/"), !path.lowercased().hasSuffix(".pub"), !path.contains("\0") else {
            throw Issue("请选择私钥文件。")
        }
        let fd = open(path + ".pub", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Issue("未找到同名 .pub 公钥文件，仍可选择已有私钥。") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        let limit = 8_192
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= limit,
              let data = try file.read(upToCount: limit + 1), data.count <= limit,
              let line = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !line.contains(where: \.isNewline) else {
            throw Issue("公钥应为单行 OpenSSH 公钥。")
        }
        let parts = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
        guard parts.count >= 2, ["ssh-", "ecdsa-", "sk-"].contains(where: parts[0].hasPrefix),
              let blob = Data(base64Encoded: String(parts[1])) else { throw Issue("公钥格式无效。") }
        let text = "\(parts[0]) \(blob.base64EncodedString())"
        let summary = try run(["-l", "-E", "sha256", "-f", "-"], input: text + "\n")
        let fields = summary.split(whereSeparator: \.isWhitespace)
        guard fields.count >= 2, fields[1].hasPrefix("SHA256:") else { throw Issue("无法获取公钥指纹。") }
        return PublicKey(text: text, fingerprint: String(fields[1]))
    }

    static func generate(at path: String, passphrase: String) throws {
        let fm = FileManager.default
        guard path.hasPrefix("/"), !path.hasSuffix("/"), !path.lowercased().hasSuffix(".pub"),
              !path.contains("%"), path.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Issue("请填写完整的私钥文件路径，不要使用 .pub 后缀、% 或控制字符。")
        }
        guard passphrase.utf8.count <= 512, passphrase.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Issue("口令不能包含控制字符或超过 512 字节。")
        }
        let target = URL(fileURLWithPath: path)
        let folder = target.deletingLastPathComponent()
        let pub = target.appendingPathExtension("pub")
        guard !fm.fileExists(atPath: target.path), !fm.fileExists(atPath: pub.path) else {
            throw Issue("私钥或同名公钥已存在，请换一个文件名。")
        }
        if !fm.fileExists(atPath: folder.path) {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let scratch = folder.appendingPathComponent(".gitpick-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }

        let staged = scratch.appendingPathComponent("id_ed25519")
        _ = try run(["-q", "-t", "ed25519", "-f", staged.path, "-C", "GitPick"],
                    input: "\(passphrase)\n\(passphrase)\n")
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
        _ = try publicKey(for: staged.path)

        // Hard links publish the complete files without ever replacing an existing
        // destination, even if another process creates one while ssh-keygen runs.
        guard link(staged.path, target.path) == 0 else {
            throw Issue("创建私钥失败，请检查目录权限和文件名。未覆盖已有文件。")
        }
        guard link(staged.path + ".pub", pub.path) == 0 else {
            var a = stat(), b = stat()
            if lstat(staged.path, &a) == 0, lstat(target.path, &b) == 0,
               a.st_dev == b.st_dev, a.st_ino == b.st_ino { unlink(target.path) }
            throw Issue("创建公钥失败，请确认同名 .pub 文件不存在。")
        }
    }

    private static func run(_ arguments: [String], input: String) throws -> String {
        let process = Process()
        let stdin = Pipe(), stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin", "SSH_ASKPASS_REQUIRE": "never"]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        // The input is bounded and fits the pipe. Write before launching so a
        // fast failure cannot cause SIGPIPE while sending the passphrase.
        try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        try process.run()
        guard finished.wait(timeout: .now() + 20) == .success else {
            process.terminate()
            throw Issue("密钥操作超时，请稍后重试。")
        }
        guard process.terminationStatus == 0 else { throw Issue("密钥操作失败，请检查文件格式和目录权限。") }
        return String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }
}
