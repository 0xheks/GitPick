import Foundation

/// Only the signed helper touches the vault, so the GUI, CLI and Git use the same Keychain client.
enum CredentialBridge {
    struct Request: Codable {
        let ref: HTTPSCredential
        let token: String?
    }
    static func put(_ token: String, for ref: HTTPSCredential) throws {
        guard HTTPSCredential.validToken(token) else { throw GitEngine.Issue("请输入有效的 HTTPS 访问令牌。") }
        try perform("register", ref, token)
    }
    static func remove(_ ref: HTTPSCredential) throws { try perform("remove", ref, nil) }
    static func check(_ ref: HTTPSCredential) throws { try perform("check", ref, nil) }
    static func verify(_ ref: HTTPSCredential) throws { try perform("verify", ref, nil) }

    private static func perform(_ operation: String, _ ref: HTTPSCredential, _ token: String?) throws {
        let process = Process()
        process.executableURL = ManagedHTTPS.executable
        process.arguments = [operation]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        var env = ProcessInfo.processInfo.environment.filter { ["HOME", "TMPDIR", "USER", "LOGNAME"].contains($0.key) }
        env["PATH"] = "/usr/bin:/bin"
        #if GITPICK_TESTING
        env["GITPICK_LIBRARY"] = ProcessInfo.processInfo.environment["GITPICK_LIBRARY"]
        #endif
        process.environment = env
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let payload = try JSONEncoder().encode(Request(ref: ref, token: token))
        // A helper that dies at launch closes its end first. Fail the write below
        // instead of taking a SIGPIPE, which would terminate GitPick itself.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { throw GitEngine.Issue("无法启动 GitPick 凭据助手，请检查应用是否完整。") }
        do {
            try input.fileHandleForWriting.write(contentsOf: payload)
            try input.fileHandleForWriting.close()
        } catch {
            if process.isRunning { process.terminate() }
            throw GitEngine.Issue("无法与凭据助手通信。")
        }
        guard done.wait(timeout: .now() + 30) == .success else {
            if process.isRunning { process.terminate() }
            throw GitEngine.Issue("凭据助手超时，请检查网络或钥匙串授权后重试。")
        }
        let response = output.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0 else {
            let hint = String(decoding: response.prefix(512), as: UTF8.self)
            throw GitEngine.Issue(hint.isEmpty ? "无法使用该托管凭据，请重新绑定令牌。" : hint)
        }
    }
}
