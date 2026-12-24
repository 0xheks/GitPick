#if !GITPICK_TESTING
#error("Test-only vault must never ship in the application")
#endif
import Foundation

enum HTTPSIdentity {
    static func supports(_ host: String) -> Bool { false }
    static func verify(_ token: String, for ref: HTTPSCredential) throws -> String? { nil }
}

enum HTTPSVault {
    static func file(_ ref: HTTPSCredential) throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["GITPICK_LIBRARY"], path.hasPrefix("/") else { throw GitEngine.Issue("Missing fixture") }
        return URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(ref.id.uuidString + ".fake")
    }
    static func get(_ ref: HTTPSCredential) throws -> String {
        try String(contentsOf: file(ref), encoding: .utf8).trimmingCharacters(in: .newlines)
    }
    static func remove(_ ref: HTTPSCredential) throws { try FileManager.default.removeItem(at: file(ref)) }
    static func put(_ token: String, for ref: HTTPSCredential) throws {
        try Data(token.utf8).write(to: file(ref), options: .withoutOverwriting)
    }
}
