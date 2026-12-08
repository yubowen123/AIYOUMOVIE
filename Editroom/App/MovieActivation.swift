import AppKit
import Foundation

private final class MovieActivationRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct MovieActivationAccountConfiguration: Decodable {
    enum Mode: String, Decodable { case phone, email }

    let mode: Mode
}

private final class MovieActivationClient {
    struct Account: Decodable {
        enum State: String, Decodable {
            case active
            case activationRequired = "activation_required"
        }
        let state: State
        let deviceToken: String?
        let accountLabel: String?
        let grant: String?
    }

    struct License: Decodable {
        let active: Bool
        let accountLabel: String?
        let grant: String?
    }

    struct SignedOut: Decodable { let ok: Bool }
    private struct ErrorReply: Decodable { let code: String? }

    enum Failure: Error {
        case badConfiguration
        case badResponse
        case disconnected
        case revoked
        case keychain
        case invalidGrant
        case serverUpdatePending
        case service(String)
    }

    private static let setting = "AIYOUMOVIEActivationOrigin"
    let origin: URL?
    private let session: URLSession

    init() {
        let configured = Bundle.main.object(forInfoDictionaryKey: Self.setting) as? String
        origin = Self.validatedOrigin(configured ?? "https://movie-activate.glimmervibe.cn")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForResource = 15
        session = URLSession(configuration: configuration, delegate: MovieActivationRedirects(), delegateQueue: nil)
    }

    private static func validatedOrigin(_ text: String) -> URL? {
        guard let parts = URLComponents(string: text), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else { return nil }
        switch parts.scheme {
        case "https": return parts.url
#if AIYOU_ACTIVATION_TEST
        case "http" where host == "127.0.0.1" && parts.port != nil: return parts.url
#endif
        default: return nil
        }
    }

    static func credential(_ string: String, range: ClosedRange<Int> = 20...512) -> Bool {
        range.contains(string.utf8.count) && string.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    func configuration() async throws -> MovieActivationAccountConfiguration {
        try await request("/v1/desktop/config")
    }

    func authenticate(_ fields: [String: String]) async throws -> Account {
        try await request("/v1/desktop/login", fields: fields)
    }

    func status(_ token: String) async throws -> License {
        try await request("/v1/device/status", fields: [:], token: token)
    }

    func revoke(_ token: String) async {
        let _: SignedOut? = try? await request("/v1/device/logout", fields: [:], token: token)
    }

    private func request<Response: Decodable>(_ path: String, fields: [String: String]? = nil,
                                              token: String? = nil) async throws -> Response {
        guard let origin, let target = URL(string: path, relativeTo: origin)?.absoluteURL else {
            throw Failure.badConfiguration
        }
        var request = URLRequest(url: target, timeoutInterval: 10)
        if let fields {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(fields)
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(MovieLanguage.current.rawValue, forHTTPHeaderField: "Accept-Language")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse, data.count <= 32_768 else { throw Failure.badResponse }
        switch response.statusCode {
        case 200...299: break
        default:
            if path == "/v1/device/status", [401, 403].contains(response.statusCode) { throw Failure.revoked }
            if let reply = try? JSONDecoder().decode(ErrorReply.self, from: data), let code = reply.code {
                throw Failure.service(code)
            }
            if response.statusCode == 429 { throw Failure.service("RATE_LIMITED") }
            if (500...599).contains(response.statusCode) { throw Failure.disconnected }
            throw Failure.badResponse
        }
        do { return try JSONDecoder().decode(Response.self, from: data) }
        catch { throw Failure.badResponse }
    }
}

@MainActor
private struct MovieActivationVault {
    let origin: URL?
    private static let suppressed = "movie.activation.keychainSuppressed"

    private var credential: MovieKeychainCredential {
        var service = "com.aiyou.movie.activation"
#if AIYOU_ACTIVATION_TEST
        service += ".test"
#endif
        return MovieKeychainCredential(service: service, account: origin?.absoluteString ?? "")
    }

    func read() throws -> String? {
        guard origin != nil, !UserDefaults.standard.bool(forKey: Self.suppressed) else { return nil }
        do {
            guard let data = try credential.read() else { return nil }
            guard let token = String(data: data, encoding: .utf8),
                  MovieActivationClient.credential(token) else { throw MovieActivationClient.Failure.keychain }
            return token
        } catch { throw MovieActivationClient.Failure.keychain }
    }

    func save(_ token: String) throws {
        do { try credential.save(Data(token.utf8)) }
        catch { throw MovieActivationClient.Failure.keychain }
        UserDefaults.standard.removeObject(forKey: Self.suppressed)
    }

    func clear() {
        // If the keychain is locked when the user signs out, never reuse its stale entry at launch.
        UserDefaults.standard.set(true, forKey: Self.suppressed)
        if origin != nil { credential.clear() }
    }
}

@MainActor
final class MovieActivation: ObservableObject {
    static let shared = MovieActivation()

    enum Phase {
        case checking, locked, active(account: String?)
    }

    enum Notice: Equatable {
        case unavailable, configuration, invalidResponse, expired, signedOut, revoked, keychain
        case invalidGrant, leaseExpired, incomplete, invalidCredentials, rateLimited, serverUpdatePending

        var text: String {
            switch self {
            case .unavailable:
                return MovieLanguage.text("无法连接登录服务。请检查网络后重试。", "Couldn’t connect to the sign-in service. Check your connection and retry.")
            case .configuration:
                return MovieLanguage.text("此版本的登录服务地址无效。", "This build’s sign-in service address is invalid.")
            case .invalidResponse:
                return MovieLanguage.text("暂时无法验证设备授权，请重试。", "Device authorization couldn’t be verified. Please try again.")
            case .expired:
                return MovieLanguage.text("本次登录已过期，请重新登录。", "Your sign-in expired. Please sign in again.")
            case .signedOut:
                return MovieLanguage.text("已退出登录。", "You’ve signed out.")
            case .revoked:
                return MovieLanguage.text("当前设备的授权已失效，请重新登录。", "This device’s authorization has expired. Sign in again to continue.")
            case .keychain:
                return MovieLanguage.text("无法读取此设备的授权凭证。请在应用内重新登录，或解锁 macOS 钥匙串后重试。",
                                          "Couldn’t access this device’s credentials. Sign in again or unlock macOS Keychain and retry.")
            case .invalidGrant:
                return MovieLanguage.text("服务端授权凭证无法验证。请重试。", "The server’s authorization could not be verified. Try again.")
            case .leaseExpired:
                return MovieLanguage.text("授权已到期。请连网重新验证。", "Authorization expired. Reconnect to verify it again.")
            case .incomplete:
                return MovieLanguage.text("请检查账号和密码。", "Check the account and password.")
            case .invalidCredentials:
                return MovieLanguage.text("账号或密码有误，请重试。", "The account or password is incorrect. Try again.")
            case .rateLimited:
                return MovieLanguage.text("操作过于频繁，请稍后重试。", "Too many attempts. Try again shortly.")
            case .serverUpdatePending:
                return MovieLanguage.text("登录服务正在升级，请稍后重试。", "The sign-in service is being updated. Please try again shortly.")
            }
        }
    }

    struct AccessDenied: LocalizedError {
        var errorDescription: String? {
            MovieLanguage.text("请验证 AIYOUMOVIE 的有效授权后再操作。", "Verify your AIYOUMOVIE authorization before continuing.")
        }
    }

    @Published private(set) var phase = Phase.checking
    @Published private(set) var notice: Notice?
    @Published private(set) var hasSavedSession = false
    @Published private(set) var accountConfiguration: MovieActivationAccountConfiguration?
    @Published private(set) var loadingConfiguration = false
    @Published private(set) var busy = false

    var isActive: Bool { permits(.projects) }
    var account: String? {
        if case .active(let account) = phase { return account }
        return nil
    }

    private let client = MovieActivationClient()
    private var vault: MovieActivationVault { MovieActivationVault(origin: client.origin) }
    private var workflow: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var refresh: Task<Void, Never>?
    private var token: String?
    private var grant: MovieActivationGrant?
    private var lastCheck: ContinuousClock.Instant?

    func permits(_ scope: MovieActivationGrant.Scope) -> Bool {
        grant?.permits(scope) == true
    }

    func require(_ scope: MovieActivationGrant.Scope) throws {
        guard permits(scope) else { throw AccessDenied() }
    }

    func startOnLaunch() {
        guard case .checking = phase, workflow == nil else { return }
        checkSavedSession()
    }

    func checkSavedSession() {
        guard !isActive, workflow == nil else { return }
        phase = .checking
        perform {
            do {
                guard let saved = try self.vault.read() else {
                    self.hasSavedSession = false
                    self.phase = .locked
                    return
                }
                self.hasSavedSession = true
                let license = try await self.client.status(saved)
                try Task.checkCancellation()
                guard license.active else { self.lock(.revoked); return }
                let grant = try self.verifiedGrant(license.grant, token: saved)
                self.allow(saved, grant: grant, account: license.accountLabel)
            } catch MovieActivationClient.Failure.revoked {
                self.lock(.revoked)
            } catch {
                self.phase = .locked
                throw error
            }
        }
    }

    func loadAccountConfiguration() {
        guard accountConfiguration == nil, !loadingConfiguration else { return }
        loadingConfiguration = true
        Task {
            defer { loadingConfiguration = false }
            accountConfiguration = try? await client.configuration()
        }
    }

    func clearAccountNotice() {
        guard case .locked = phase, !busy else { return }
        notice = nil
    }

    func submitAccount(account: String, password: String) {
        guard case .locked = phase, workflow == nil else { return }
        guard !password.isEmpty, var fields = accountFields(account) else { notice = .incomplete; return }
        fields["password"] = password
        perform {
            let result = try await self.client.authenticate(fields)
            try self.accept(result)
        }
    }

    private func accountFields(_ input: String) -> [String: String]? {
        let account = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !account.isEmpty else { return nil }
        let mode = accountConfiguration?.mode ?? (account.contains("@") ? .email : .phone)
        return [mode.rawValue: account]
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        busy = true
        notice = nil
        workflow = Task {
            defer { busy = false; workflow = nil }
            do { try await operation() }
            catch { notice = message(for: error) }
        }
    }

    private func accept(_ result: MovieActivationClient.Account) throws {
        guard result.state == .active else { throw MovieActivationClient.Failure.serverUpdatePending }
        guard let token = result.deviceToken, MovieActivationClient.credential(token, range: 43...43) else {
            throw MovieActivationClient.Failure.badResponse
        }
        let grant = try verifiedGrant(result.grant, token: token)
        try vault.save(token)
        allow(token, grant: grant, account: result.accountLabel)
    }

    func recheckWhileRunning() {
        guard case .active = phase, refresh == nil, let token else { return }
        guard isActive else { lock(.leaseExpired, retainSession: true); return }
        guard
              lastCheck.map({ $0.duration(to: .now) >= .seconds(15) }) ?? true else { return }
        lastCheck = .now
        refresh = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { refresh = nil } }
            do {
                let license = try await client.status(token)
                try Task.checkCancellation()
                guard license.active else { lock(.revoked); return }
                grant = try verifiedGrant(license.grant, token: token)
            } catch MovieActivationClient.Failure.revoked {
                if !Task.isCancelled { lock(.revoked) }
            } catch MovieActivationClient.Failure.invalidGrant {
                if !Task.isCancelled { lock(.invalidGrant, retainSession: true) }
            } catch {
                // A temporary network failure doesn't interrupt an already authenticated edit.
            }
        }
    }

    func signOut() {
        guard let token, isActive else { return }
        lock(.signedOut)
        Task { await client.revoke(token) }
    }

    private func verifiedGrant(_ compact: String?, token: String) throws -> MovieActivationGrant {
        guard let compact, let grant = MovieActivationGrant.verify(compact, token: token),
              grant.permits(.projects) else { throw MovieActivationClient.Failure.invalidGrant }
        return grant
    }

    private func safeLabel(_ account: String?) -> String? {
        guard let account else { return nil }
        let label = String(account.prefix(72).unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? nil : label
    }

    private func allow(_ token: String, grant: MovieActivationGrant, account: String?) {
        self.token = token
        self.grant = grant
        hasSavedSession = true
        lastCheck = .now
        phase = .active(account: safeLabel(account))
        notice = nil
        monitor?.cancel()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                guard let deadline = self?.grant?.deadline else { return }
                let until = min(deadline, ContinuousClock.now.advanced(by: .seconds(90)))
                do { try await Task.sleep(until: until, clock: .continuous) } catch { return }
                guard let self, case .active = phase else { return }
                guard isActive else { lock(.leaseExpired, retainSession: true); return }
                recheckWhileRunning()
            }
        }
    }

    private func lock(_ reason: Notice, retainSession: Bool = false) {
        let wasActive: Bool
        if case .active = phase { wasActive = true } else { wasActive = false }
        grant = nil
        phase = .locked
        token = nil
        refresh?.cancel()
        refresh = nil
        monitor?.cancel()
        monitor = nil
        if !retainSession {
            vault.clear()
            hasSavedSession = false
        }
        notice = reason
        if wasActive { AppDelegate.shared?.gateDidLock() }
    }

    private func message(for error: Error) -> Notice {
        switch error {
        case MovieActivationClient.Failure.keychain: return .keychain
        case MovieActivationClient.Failure.badConfiguration: return .configuration
        case MovieActivationClient.Failure.badResponse: return .invalidResponse
        case MovieActivationClient.Failure.revoked: return .revoked
        case MovieActivationClient.Failure.invalidGrant: return .invalidGrant
        case MovieActivationClient.Failure.serverUpdatePending: return .serverUpdatePending
        case MovieActivationClient.Failure.service(let code):
            switch code {
            case "LOGIN_REQUIRED", "SESSION_EXPIRED", "DESKTOP_SESSION_EXPIRED": return .expired
            case "ACCESS_REVOKED": return .revoked
            case "INVALID_CREDENTIALS": return .invalidCredentials
            case "INPUT_INVALID": return .incomplete
            case "RATE_LIMITED": return .rateLimited
            default: return .unavailable
            }
        default: return .unavailable
        }
    }
}
