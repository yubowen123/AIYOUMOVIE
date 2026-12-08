import Foundation

@MainActor
enum MovieAgentCredentials {
#if AIYOU_ACTIVATION_TEST
    private static let service = "com.aiyou.movie.deepseek.test"
#else
    private static let service = "com.aiyou.movie.deepseek"
#endif
    private static let credential = MovieKeychainCredential(service: service, account: "api-key")

    static func current() throws -> String? {
        if let key = environmentKey { return key }
        guard let data = try credential.read() else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static var environmentKey: String? {
        guard let value = ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"], !value.isEmpty else { return nil }
        return value
    }

    static var usesEnvironmentKey: Bool { environmentKey != nil }

    static func hasSavedKey() throws -> Bool {
        try credential.read()?.isEmpty == false
    }

    static func save(_ key: String) throws {
        let data = Data(key.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard !data.isEmpty else { throw MovieAgentError("请输入 DeepSeek API Key。") }
        do { try credential.save(data) }
        catch let error as MovieKeychainCredential.Failure {
            throw MovieAgentError(MovieLanguage.text("无法将 API Key 保存到 macOS 钥匙串（\(error.status)）。",
                                                      "Couldn’t save the API key in macOS Keychain (\(error.status))."))
        }
    }

    static func removeSavedKey() throws {
        credential.clear()
        guard try !hasSavedKey() else {
            throw MovieAgentError(MovieLanguage.text("无法移除已保存的 DeepSeek Key。",
                                                      "The saved DeepSeek key could not be removed."))
        }
    }
}
