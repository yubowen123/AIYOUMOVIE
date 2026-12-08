import AppKit
import CryptoKit
import Foundation

struct MovieAppUpdate: Equatable, Sendable {
    let version: String
    let filename: String
    let size: Int64
    let sha256: String

    fileprivate init(version: String, filename: String, size: Int64, sha256: String) {
        self.version = version
        self.filename = filename
        self.size = size
        self.sha256 = sha256
    }
}

enum MovieAppUpdateError: LocalizedError {
    case connection, invalidCatalog, invalidInstaller, openInstaller

    var errorDescription: String? {
        switch self {
        case .connection:
            MovieLanguage.text("无法连接更新服务，请稍后重试。", "The update service could not be reached. Try again later.")
        case .invalidCatalog:
            MovieLanguage.text("无法验证更新清单。", "The update catalog could not be verified.")
        case .invalidInstaller:
            MovieLanguage.text("安装包校验失败，请重新下载。", "The installer failed verification. Download it again.")
        case .openInstaller:
            MovieLanguage.text("macOS 无法打开已下载的安装包。", "macOS could not open the downloaded installer.")
        }
    }
}

enum MovieAppUpdateFeed {
    private struct Envelope: Decodable {
        let payload: String
        let signature: String
    }

    private struct Catalog: Decodable {
        struct Artifact: Decodable {
            let filename: String
            let size: Int64
            let sha256: String
        }

        let schema: Int
        let version: String
        let platforms: [String: Artifact]
    }

    private static let origin = URL(string: "https://movie-activate.glimmervibe.cn/updates/v1/")!
    private static let manifestLimit = 65_536
    private static let signingPrefix = "AIYOUMOVIE app updates v1\n"

    static func check(currentVersion: String, bundle: Bundle = .main) async throws -> MovieAppUpdate? {
        guard let resource = bundle.url(forResource: "ActivationSigningPublicKey", withExtension: "txt"),
              let text = try? String(contentsOf: resource, encoding: .utf8),
              let bytes = decode(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: bytes) else {
            throw MovieAppUpdateError.invalidCatalog
        }
        let url = origin.appendingPathComponent("app.json")
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let (body, response) = try await session.bytes(for: request(url, accept: "application/json"))
        try validate(response, url: url)
        guard response.expectedContentLength <= manifestLimit else { throw MovieAppUpdateError.invalidCatalog }
        var data = Data()
        for try await byte in body {
            guard data.count < manifestLimit else { throw MovieAppUpdateError.invalidCatalog }
            data.append(byte)
        }
        return try verifiedUpdate(data, currentVersion: currentVersion, key: key)
    }

    static func verifiedUpdate(_ data: Data, currentVersion: String,
                               key: Curve25519.Signing.PublicKey) throws -> MovieAppUpdate? {
        guard data.count <= manifestLimit,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              let payload = decode(envelope.payload), let signature = decode(envelope.signature),
              signature.count == 64,
              key.isValidSignature(signature, for: Data((signingPrefix + envelope.payload).utf8)),
              let catalog = try? JSONDecoder().decode(Catalog.self, from: payload), catalog.schema == 1,
              let available = versionParts(catalog.version), let current = versionParts(currentVersion) else {
            throw MovieAppUpdateError.invalidCatalog
        }
        guard current.lexicographicallyPrecedes(available) else { return nil }
        guard let artifact = catalog.platforms["macos-arm64"],
              artifact.filename == "AIYOUMOVIE-\(catalog.version)-macos-arm64.dmg",
              (1...2_147_483_648).contains(artifact.size),
              artifact.sha256.utf8.count == 64,
              artifact.sha256.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
            throw MovieAppUpdateError.invalidCatalog
        }
        return MovieAppUpdate(version: catalog.version, filename: artifact.filename,
                              size: artifact.size, sha256: artifact.sha256.lowercased())
    }

    static func download(_ update: MovieAppUpdate) async throws -> URL {
        let url = origin.appendingPathComponent(update.filename)
        let session = makeSession(expectedSize: update.size)
        defer { session.invalidateAndCancel() }
        let (downloaded, response) = try await session.download(for: request(url, accept: "application/octet-stream"))
        defer { try? FileManager.default.removeItem(at: downloaded) }
        try validate(response, url: url)
        guard response.expectedContentLength < 0 || response.expectedContentLength == update.size else {
            throw MovieAppUpdateError.invalidInstaller
        }
        let verification = Task.detached(priority: .utility) {
            try verifyInstaller(downloaded, update: update)
            try Task.checkCancellation()
            let files = FileManager.default
            let root = try files.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let folder = root.appendingPathComponent("com.aiyou.movie/Updates", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let installer = folder.appendingPathComponent(update.filename)
            do { try files.moveItem(at: downloaded, to: installer) }
            catch {
                try? files.removeItem(at: folder)
                throw error
            }
            return installer
        }
        return try await withTaskCancellationHandler {
            try await verification.value
        } onCancel: {
            verification.cancel()
        }
    }

    static func verifyInstaller(_ url: URL, update: MovieAppUpdate) throws {
        let source = try FileHandle(forReadingFrom: url)
        defer { try? source.close() }
        var remaining = update.size
        var digest = SHA256()
        while let block = try source.read(upToCount: 1_048_576), !block.isEmpty {
            try Task.checkCancellation()
            remaining -= Int64(block.count)
            guard remaining >= 0 else { throw MovieAppUpdateError.invalidInstaller }
            digest.update(data: block)
        }
        let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard remaining == 0, hash == update.sha256 else { throw MovieAppUpdateError.invalidInstaller }
    }

    private static func request(_ url: URL, accept: String) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        return request
    }

    private static func validate(_ response: URLResponse, url: URL) throws {
        guard let response = response as? HTTPURLResponse, response.statusCode == 200, response.url == url else {
            throw MovieAppUpdateError.connection
        }
    }

    private static func makeSession(expectedSize: Int64? = nil) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForResource = expectedSize == nil ? 30 : 900
        return URLSession(configuration: configuration,
                          delegate: MovieAppUpdateTransfer(expectedSize: expectedSize), delegateQueue: nil)
    }

    private static func versionParts(_ version: String) -> [UInt]? {
        let components = version.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 3, components.allSatisfy({ part in
            !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) }
                && (part.count == 1 || part.first != "0")
        }) else { return nil }
        let values = components.compactMap { UInt($0) }
        return values.count == 3 ? values : nil
    }

    private static func decode(_ encoded: String) -> Data? {
        guard !encoded.isEmpty, encoded.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }) else { return nil }
        let base64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
        return Data(base64Encoded: base64 + padding)
    }
}

private final class MovieAppUpdateTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let expectedSize: Int64?

    init(expectedSize: Int64?) {
        self.expectedSize = expectedSize
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let expectedSize else { return }
        if totalBytesWritten > expectedSize || (totalBytesExpectedToWrite >= 0 && totalBytesExpectedToWrite != expectedSize) {
            downloadTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
}

@MainActor
final class MovieAppUpdates: ObservableObject {
    static let shared = MovieAppUpdates()

    enum Status {
        case idle, checking, current, available(MovieAppUpdate), downloading(MovieAppUpdate), opened(MovieAppUpdate)
        case cancelling(MovieAppUpdate), cancelled(MovieAppUpdate)
        case failed(MovieAppUpdateError, retry: MovieAppUpdate?)
    }

    let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    @Published private(set) var status: Status = .idle
    private var downloadTask: Task<Void, Never>?
    var hasActiveDownload: Bool { downloadTask != nil }

    var busy: Bool {
        switch status {
        case .checking, .downloading, .cancelling: true
        default: false
        }
    }

    var available: MovieAppUpdate? {
        switch status {
        case .available(let update), .cancelled(let update), .failed(_, let update?): update
        default: nil
        }
    }

    func check() {
        guard !busy else { return }
        status = .checking
        Task {
            do {
                let update = try await MovieAppUpdateFeed.check(currentVersion: currentVersion)
                status = update.map(Status.available) ?? .current
            } catch {
                status = .failed(error as? MovieAppUpdateError ?? .connection, retry: nil)
            }
        }
    }

    func downloadAndOpen() {
        guard let update = available else { return }
        status = .downloading(update)
        downloadTask = Task {
            defer { downloadTask = nil }
            do {
                let installer = try await MovieAppUpdateFeed.download(update)
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: installer.deletingLastPathComponent())
                    throw CancellationError()
                }
                guard NSWorkspace.shared.open(installer) else { throw MovieAppUpdateError.openInstaller }
                status = .opened(update)
            } catch {
                status = Task.isCancelled ? .cancelled(update) : .failed(error as? MovieAppUpdateError ?? .connection, retry: update)
            }
        }
    }

    func cancelDownload() {
        guard case .downloading(let update) = status else { return }
        status = .cancelling(update)
        downloadTask?.cancel()
    }

    func cancelDownloadAndWait() async {
        let task = downloadTask
        cancelDownload()
        await task?.value
    }
}
