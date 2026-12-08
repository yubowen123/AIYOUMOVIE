import AVFoundation
import CryptoKit
import Foundation

struct MovieAudioAsset: Codable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case bgm, sfx }

    let id: String
    let kind: Kind
    let title: String
    let titleZh: String?
    let category: String
    let tags: [String]
    let source: String
    let sourceURL: URL
    let downloadURL: URL
    let license: String
    let licenseURL: URL
    let author: String
    let attribution: String?
    let fileExtension: String
    let duration: Double?
    let bytes: Int64?
    let sha256: String?
    let sha1: String?

    var displayTitle: String { MovieLanguage.current == .chinese ? titleZh ?? title : title }

    var creditText: String {
        [title + " — " + author, attribution ?? "", sourceURL.absoluteString, license + " " + licenseURL.absoluteString,
         "Audio used in AIYOUMOVIE may be converted to AAC or edited for the project."]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    func matches(_ query: String) -> Bool {
        let fields = ([title, titleZh ?? "", category, author, source, license] + tags).joined(separator: " ")
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { fields.localizedStandardContains(String($0)) }
    }
}

actor MovieAudioLibrary {
    enum Source: String, Sendable { case catalog, commons, downloaded }

    struct Local: Codable, Sendable {
        let asset: MovieAudioAsset
        let filename: String
        let duration: Double
    }

    struct Preview: Sendable {
        let file: URL
        let temporaryDirectory: URL?
    }

    enum Failure: LocalizedError, Sendable {
        case catalog, source, network, size, integrity, decode, missing

        var errorDescription: String? {
            switch self {
            case .catalog: MovieLanguage.text("无法读取精选音频目录。", "Could not read the curated audio catalog.")
            case .source: MovieLanguage.text("此音频没有可核验的来源或授权。", "This audio lacks a verified source or license.")
            case .network: MovieLanguage.text("无法访问音频来源，请检查网络后重试。", "Could not reach the audio source. Check your connection and retry.")
            case .size: MovieLanguage.text("此音频超过下载大小或时长限制。", "This audio exceeds the download size or length limit.")
            case .integrity: MovieLanguage.text("下载的文件与来源记录不匹配，请重新搜索或重试。", "The downloaded file did not match its source record. Search again or retry.")
            case .decode: MovieLanguage.text("无法解码该音频文件。", "Could not decode this audio file.")
            case .missing: MovieLanguage.text("找不到此音频，请重新搜索。", "Could not find this audio. Search again.")
            }
        }
    }

    static let shared = MovieAudioLibrary()
    private static let maxBytes: Int64 = 96 * 1024 * 1024
    private static let maxSeconds: Double = 1800
    private static let extensions: Set<String> = ["wav", "mp3", "ogg", "oga", "opus", "flac", "m4a", "aac", "aif", "aiff"]
    private static let mediaHosts: Set<String> = ["raw.githubusercontent.com", "media.githubusercontent.com", "upload.wikimedia.org"]
    private static let agent = "AIYOUMOVIE/0.1.13 (https://aiyou.love/)"

    private struct Catalog: Decodable {
        let version: Int
        let items: [MovieAudioAsset]
    }

    private let root: URL
    private let catalogFile: URL?
    private var curated: [MovieAudioAsset]?
    private var online: [String: MovieAudioAsset] = [:]
    private var inflight: [String: Task<URL, Error>] = [:]
    private var indexed: [String: Local]?

    init(root: URL? = nil, catalogFile: URL? = Bundle.main.url(forResource: "AudioCatalog", withExtension: "json")) {
        let override = ProcessInfo.processInfo.environment["AIYOUMOVIE_AUDIO_LIBRARY_HOME"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        self.root = root ?? override ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AIYOUMOVIE/AudioLibrary", isDirectory: true)
        self.catalogFile = catalogFile
    }

    func catalog() throws -> [MovieAudioAsset] {
        if let curated { return curated }
        guard let catalogFile,
              let data = try? Data(contentsOf: catalogFile),
              let entries = try? JSONDecoder().decode(Catalog.self, from: data), entries.version == 1 else {
            throw Failure.catalog
        }
        var seen = Set<String>()
        let valid = entries.items.filter { Self.isTrusted($0) && seen.insert($0.id).inserted }
        guard !valid.isEmpty else { throw Failure.catalog }
        curated = valid
        return valid
    }

    func library() -> [Local] {
        loadLocalIndex()
        return (indexed ?? [:]).values.filter { file($0) != nil }
            .sorted { $0.asset.title.localizedStandardCompare($1.asset.title) == .orderedAscending }
    }

    private func loadLocalIndex() {
        if indexed == nil {
            var records: [String: Local] = [:]
            let files = FileManager.default
            let folders = (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                          options: [.skipsHiddenFiles])) ?? []
            for folder in folders where folder.lastPathComponent.hasPrefix("asset-") {
                guard let props = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      props.isDirectory == true, props.isSymbolicLink == false,
                      let record = record(in: folder) else { continue }
                records[record.asset.id] = record
            }
            indexed = records
        }
    }

    func search(_ query: String, kind: MovieAudioAsset.Kind?, source: Source, limit: Int) async throws -> [MovieAudioAsset] {
        try await MovieActivation.shared.require(.media)
        let maximum = max(1, min(60, limit))
        if source == .commons {
            let found = try await Self.searchCommons(query, kind: kind ?? .bgm, limit: maximum)
            if online.count + found.count > 1200 { online.removeAll(keepingCapacity: true) }
            for item in found { online[item.id] = item }
            return found
        }
        let candidates = source == .downloaded ? library().map(\.asset) : try catalog()
        return Array(candidates.lazy.filter { (kind == nil || $0.kind == kind) && $0.matches(query) }.prefix(maximum))
    }

    func find(_ id: String) -> MovieAudioAsset? {
        loadLocalIndex()
        if let cached = indexed?[id], file(cached) != nil { return cached.asset }
        return (try? catalog().first(where: { $0.id == id })) ?? online[id]
    }

    func localURL(_ id: String) -> URL? {
        loadLocalIndex()
        return indexed?[id].flatMap(file)
    }

    func download(_ asset: MovieAudioAsset) async throws -> URL {
        try await MovieActivation.shared.require(.media)
        guard Self.isTrusted(asset) else { throw Failure.source }
        if let cached = localURL(asset.id) { return cached }
        if let pending = inflight[asset.id] { return try await pending.value }
        let root = self.root
        let destination = directory(for: asset.id)
        let title = Self.filename(for: asset.title)
        let prior = indexed?[asset.id]
        let pending = Task.detached { () throws -> URL in
            let files = FileManager.default
            try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let staging = root.appendingPathComponent(".download-" + UUID().uuidString, isDirectory: true)
            try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? files.removeItem(at: staging) }
            let normalized = staging.appendingPathComponent(title)
            let duration = try await Self.fetchAudio(asset, into: normalized)
            let record = Local(asset: asset, filename: title, duration: duration)
            try JSONEncoder().encode(record).write(to: staging.appendingPathComponent("source.json"), options: .withoutOverwriting)
            do { try files.moveItem(at: staging, to: destination) }
            catch {
                // Another app instance may already have published this same track.
                let expected = destination.appendingPathComponent(prior?.filename ?? title)
                guard files.isReadableFile(atPath: expected.path) else { throw error }
                return expected
            }
            return destination.appendingPathComponent(title)
        }
        inflight[asset.id] = pending
        defer { inflight[asset.id] = nil }
        let downloaded = try await pending.value
        guard let record = record(in: destination), let verified = file(record), verified == downloaded else {
            throw Failure.integrity
        }
        indexed?[asset.id] = record
        return verified
    }

    func preview(_ asset: MovieAudioAsset) async throws -> Preview {
        try await MovieActivation.shared.require(.media)
        if let saved = localURL(asset.id) { return Preview(file: saved, temporaryDirectory: nil) }
        guard Self.isTrusted(asset) else { throw Failure.source }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AIYOUMOVIE-AudioPreview-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let target = directory.appendingPathComponent("preview.m4a")
        do {
            _ = try await Self.fetchAudio(asset, into: target, preview: true)
            try Task.checkCancellation()
            return Preview(file: target, temporaryDirectory: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private func directory(for id: String) -> URL {
        let hex = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent("asset-" + hex, isDirectory: true)
    }

    private func record(in folder: URL) -> Local? {
        let receipt = folder.appendingPathComponent("source.json")
        guard let attributes = try? receipt.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              attributes.isRegularFile == true, attributes.isSymbolicLink == false,
              (1...64_000).contains(attributes.fileSize ?? 0),
              let data = try? Data(contentsOf: receipt), let record = try? JSONDecoder().decode(Local.self, from: data),
              Self.isTrusted(record.asset), record.duration.isFinite, (0...Self.maxSeconds).contains(record.duration),
              folder.lastPathComponent == directory(for: record.asset.id).lastPathComponent,
              file(record) != nil else { return nil }
        return record
    }

    private func file(_ record: Local) -> URL? {
        let name = record.filename
        guard !name.isEmpty, name.hasSuffix(".m4a"), URL(fileURLWithPath: name).lastPathComponent == name else { return nil }
        let file = directory(for: record.asset.id).appendingPathComponent(name)
        guard let props = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              props.isRegularFile == true, props.isSymbolicLink == false, (props.fileSize ?? 0) > 0 else { return nil }
        return file
    }

    private static func filename(for title: String) -> String {
        let stem = title.prefix(120).replacingOccurrences(of: #"[/\\:\p{Cc}]"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return (stem.isEmpty ? "Audio" : stem) + ".m4a"
    }

    private static func isTrusted(_ asset: MovieAudioAsset) -> Bool {
        guard asset.id.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}$"#, options: .regularExpression) != nil,
              !asset.title.isEmpty, !asset.author.isEmpty,
              supports(asset.downloadURL, hosts: mediaHosts),
              supports(asset.sourceURL, hosts: ["github.com", "commons.wikimedia.org"]),
              licenseCode(asset.licenseURL) == asset.license,
              extensions.contains(asset.fileExtension.lowercased()) else { return false }
        if let bytes = asset.bytes, !(1...maxBytes).contains(bytes) { return false }
        if let duration = asset.duration, !duration.isFinite || duration <= 0 || duration > maxSeconds { return false }
        if let hash = asset.sha256, hash.range(of: #"^[0-9a-fA-F]{64}$"#, options: .regularExpression) == nil { return false }
        if let hash = asset.sha1, hash.range(of: #"^[0-9a-fA-F]{40}$"#, options: .regularExpression) == nil { return false }
        return true
    }

    fileprivate static func supports(_ url: URL, hosts: Set<String>) -> Bool {
        url.scheme?.lowercased() == "https" && url.user == nil && url.password == nil &&
        (url.port == nil || url.port == 443) && hosts.contains(url.host?.lowercased() ?? "")
    }

    private static func licenseCode(_ url: URL) -> String? {
        guard supports(url, hosts: ["creativecommons.org"]) else { return nil }
        let path = url.pathComponents.filter { $0 != "/" }
        guard path.count == 3 || (path.count == 4 && (path[3].hasPrefix("deed") || path[3].hasPrefix("legalcode"))) else {
            return nil
        }
        switch Array(path.prefix(3)) {
        case ["publicdomain", "zero", "1.0"]: return "CC0-1.0"
        case ["licenses", "by", "4.0"]: return "CC-BY-4.0"
        case ["licenses", "by", "3.0"]: return "CC-BY-3.0"
        default: return nil
        }
    }

    private static func fetchAudio(_ asset: MovieAudioAsset, into target: URL, preview: Bool = false) async throws -> Double {
        let files = FileManager.default
        var request = URLRequest(url: asset.downloadURL, timeoutInterval: 45)
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 180
        let delegate = MovieAudioTransfer(hosts: mediaHosts, maximum: maxBytes)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let downloaded: URL
        let response: URLResponse
        do { (downloaded, response) = try await session.download(for: request) }
        catch {
            try Task.checkCancellation()
            if delegate.hitLimit { throw Failure.size }
            throw Failure.network
        }
        defer { try? files.removeItem(at: downloaded) }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let actualURL = http.url, supports(actualURL, hosts: mediaHosts) else { throw Failure.network }
        let attrs = try files.attributesOfItem(atPath: downloaded.path)
        let length = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard (1...maxBytes).contains(length) else { throw Failure.size }
        if let expected = asset.bytes, length != expected { throw Failure.integrity }
        if let expected = asset.sha256, try digest(downloaded, using: SHA256()) != expected.lowercased() { throw Failure.integrity }
        if let expected = asset.sha1, try digest(downloaded, using: Insecure.SHA1()) != expected.lowercased() { throw Failure.integrity }
        let input = target.deletingLastPathComponent().appendingPathComponent(".source-" + UUID().uuidString + "." + asset.fileExtension)
        try files.moveItem(at: downloaded, to: input)
        defer { try? files.removeItem(at: input) }
        try Task.checkCancellation()
        guard let binary = FFmpeg.binary else { throw Failure.decode }
        let duration = preview ? "20" : String(Int(maxSeconds) + 1)
        let success = await FFmpeg.run(binary, ["-protocol_whitelist", "file", "-i", input.path, "-map", "0:a:0",
                                                "-vn", "-t", duration, "-ac", "2", "-c:a", "aac", "-b:a", "192k",
                                                "-f", "mov", target.path])
        try Task.checkCancellation()
        guard success, let player = try? AVAudioPlayer(contentsOf: target), player.duration > 0 else { throw Failure.decode }
        guard preview || player.duration <= maxSeconds else { throw Failure.size }
        return player.duration
    }

    private static func digest<H: HashFunction>(_ file: URL, using algorithm: H) throws -> String {
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        var hash = algorithm
        while let data = try reader.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private struct CommonsReply: Decodable {
        struct Query: Decodable {
            struct Page: Decodable {
                struct Info: Decodable {
                    struct Metadata: Decodable { let value: String? }
                    let url: URL?
                    let descriptionurl: URL?
                    let mime: String?
                    let mediatype: String?
                    let size: Int64?
                    let duration: Double?
                    let sha1: String?
                    let extmetadata: [String: Metadata]?
                }
                struct Category: Decodable { let title: String }
                let pageid: Int
                let index: Int?
                let title: String
                let imageinfo: [Info]?
                let categories: [Category]?
            }
            let pages: [Page]?
        }
        let query: Query?
        let error: [String: String]?
    }

    private static func searchCommons(_ query: String, kind: MovieAudioAsset.Kind, limit: Int) async throws -> [MovieAudioAsset] {
        let words = String(query.prefix(96)).replacingOccurrences(of: #"[^\p{L}\p{N}\s'-]"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let equivalents = ["悬疑": "suspense", "紧张": "tension", "反转": "dramatic", "甜宠": "romantic", "甜蜜": "romantic",
                           "悲伤": "sad", "催泪": "sad piano", "古风": "chinese instrumental", "治愈": "calm", "搞笑": "comedy",
                           "热血": "action", "脚步": "footsteps", "雷声": "thunder", "雨声": "rain", "转场": "whoosh",
                           "撞击": "impact", "环境": "ambience", "开门": "door", "风声": "wind"]
        let translated = equivalents.keys.sorted { $0.count > $1.count }.reduce(words) { text, key in
            text.replacingOccurrences(of: key, with: equivalents[key] ?? key)
        }
        let term = translated.isEmpty ? (kind == .bgm ? "instrumental music" : "sound effect") : translated
        var url = URLComponents(string: "https://commons.wikimedia.org/w/api.php")!
        url.queryItems = [
            .init(name: "action", value: "query"), .init(name: "generator", value: "search"),
            .init(name: "gsrnamespace", value: "6"), .init(name: "gsrlimit", value: String(min(50, limit * 3))),
            .init(name: "gsrsearch", value: "filetype:audio " + term), .init(name: "prop", value: "imageinfo|categories"),
            .init(name: "iiprop", value: "url|mime|mediatype|size|sha1|extmetadata"),
            .init(name: "iiextmetadatafilter", value: "Artist|Attribution|LicenseUrl|LicenseShortName|Restrictions|DoNotUse|DoNotIndex"),
            .init(name: "cllimit", value: "40"), .init(name: "format", value: "json"), .init(name: "formatversion", value: "2")
        ]
        guard let endpoint = url.url else { throw Failure.source }
        var request = URLRequest(url: endpoint, timeoutInterval: 20)
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let session = URLSession(configuration: .ephemeral, delegate: MovieAudioTransfer(hosts: ["commons.wikimedia.org"], maximum: 2 * 1024 * 1024), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch {
            try Task.checkCancellation()
            throw Failure.network
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, data.count < 2 * 1024 * 1024,
              let decoded = try? JSONDecoder().decode(CommonsReply.self, from: data), decoded.error == nil else {
            throw Failure.network
        }
        let ordered = (decoded.query?.pages ?? []).sorted { ($0.index ?? .max) < ($1.index ?? .max) }
        return Array(ordered.compactMap { item(from: $0, kind: kind) }.prefix(limit))
    }

    private static func item(from page: CommonsReply.Query.Page, kind: MovieAudioAsset.Kind) -> MovieAudioAsset? {
        guard let info = page.imageinfo?.first, info.mediatype == "AUDIO", let sha1 = info.sha1,
              let audio = info.url, let source = info.descriptionurl,
              let mime = info.mime, mime.hasPrefix("audio/") || mime == "application/ogg",
              let values = info.extmetadata else { return nil }
        let extensionName = audio.pathExtension.lowercased()
        guard let seconds = info.duration, kind == .bgm ? seconds >= 15 : seconds <= 180 else { return nil }
        if ["Restrictions", "DoNotUse", "DoNotIndex"].contains(where: { !(values[$0]?.value ?? "").isEmpty }) { return nil }
        let skipped = ["copyright violation", "no permission", "do not use", "do not index", "deletion request", "copyvio"]
        if (page.categories ?? []).contains(where: { category in skipped.contains { category.title.localizedCaseInsensitiveContains($0) } }) { return nil }
        guard let rawLicense = values["LicenseUrl"]?.value, var licenseURL = URLComponents(string: rawLicense),
              ["http", "https"].contains(licenseURL.scheme?.lowercased() ?? "") else { return nil }
        licenseURL.scheme = "https"
        guard let license = licenseURL.url, let code = licenseCode(license) else { return nil }
        let title = plainText((page.title as NSString).deletingPathExtension.replacingOccurrences(of: #"^File:"#, with: "", options: .regularExpression))
        let credit = plainText(values["Attribution"]?.value ?? "")
        let artist = plainText(values["Artist"]?.value ?? credit)
        guard code == "CC0-1.0" || (!artist.isEmpty && !["unknown", "unknown author", "anonymous"].contains(artist.lowercased())) else { return nil }
        let item = MovieAudioAsset(id: "commons-" + String(page.pageid) + "-" + sha1, kind: kind, title: title, titleZh: nil,
                                   category: "commons", tags: [], source: "Wikimedia Commons", sourceURL: source,
                                   downloadURL: audio, license: code, licenseURL: license,
                                   author: artist.isEmpty ? "Wikimedia Commons contributor" : artist,
                                   attribution: credit.isEmpty || credit == artist ? nil : credit,
                                   fileExtension: extensionName, duration: seconds, bytes: info.size, sha256: nil, sha1: sha1)
        return isTrusted(item) ? item : nil
    }

    private static func plainText(_ html: String) -> String {
        let bare = String(html.prefix(3000)).replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        let values = ["&amp;": "&", "&quot;": "\"","&apos;": "'", "&#39;": "'", "&nbsp;": " ", "&lt;": "<", "&gt;": ">"]
        let decoded = values.reduce(bare) { $0.replacingOccurrences(of: $1.key, with: $1.value) }
        return String(decoded.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(300))
    }
}

private final class MovieAudioTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let hosts: Set<String>
    let maximum: Int64
    private let lock = NSLock()
    private var limit = false

    var hitLimit: Bool { lock.withLock { limit } }

    init(hosts: Set<String>, maximum: Int64) {
        self.hosts = hosts
        self.maximum = maximum
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let safe = request.url.map { MovieAudioLibrary.supports($0, hosts: hosts) } ?? false
        completionHandler(safe ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesWritten > maximum || totalBytesExpectedToWrite > maximum else { return }
        lock.withLock { limit = true }
        downloadTask.cancel()
    }
}
