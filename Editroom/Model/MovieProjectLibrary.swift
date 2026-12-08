import Foundation

struct MovieProjectEntry: Identifiable {
    let id: String
    let url: URL
    let isAvailable: Bool
    let isManaged: Bool
    let updatedAt: Date?
    let name: String
    let customCover: URL?
    let fileIdentity: DocumentLocation.Identity?
}

enum MovieProjectLibraryError: LocalizedError {
    case invalidName
    case busy
    case unavailable(URL)
    case unreadable(URL)
    case invalidCover
    case changed(String)

    var errorDescription: String? {
        switch self {
        case .invalidName:
            MovieLanguage.text("请输入名称，避免以句点开头或使用斜杠、冒号。", "Enter a name that doesn’t begin with a period or contain a slash or colon.")
        case .busy:
            MovieLanguage.text("请等当前剪辑操作结束后再切换项目。", "Wait for the current editing operation to finish before switching projects.")
        case .unavailable(let url):
            MovieLanguage.text("找不到项目“\(url.lastPathComponent)”。", "Can’t find “\(url.lastPathComponent)”.")
        case .unreadable(let url):
            MovieLanguage.text("无法读取项目“\(url.lastPathComponent)”。", "Can’t open “\(url.lastPathComponent)”.")
        case .invalidCover:
            MovieLanguage.text("无法读取此图片，请选择有效的封面。", "Can’t read this image. Choose a supported cover.")
        case .changed(let name):
            MovieLanguage.text("项目“\(name)”的文件已发生变化。请刷新项目列表后重试。", "The file for “\(name)” has changed. Refresh Projects and try again.")
        }
    }
}

/// Private index of projects opened by the editor. Files outside its managed folders stay where they are.
@MainActor
enum MovieProjectLibrary {
    private struct Record: Codable {
        let path: String
        let bookmark: Data?
        let folderBookmark: Data?
        let lastOpened: Date?
        var displayName: String?
        var cover: UUID?
        var metadataChangedAt: Date?

        init(url: URL, lastOpened: Date? = nil, retaining previous: Record? = nil) {
            path = url.path
            bookmark = Bookmark.make(path)
            folderBookmark = Bookmark.make(url.deletingLastPathComponent().path)
            self.lastOpened = lastOpened
            displayName = previous?.displayName
            cover = previous?.cover
            metadataChangedAt = previous?.metadataChangedAt
        }

        var url: URL { URL(fileURLWithPath: path) }

        @MainActor func resolve() -> URL? {
            if MovieProjectLibrary.isAvailable(url) { return url }
            if let path = Bookmark.resolve(bookmark) {
                let moved = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
                if MovieProjectLibrary.isAvailable(moved) { return moved }
            }
            guard let folder = Bookmark.resolve(folderBookmark) else { return nil }
            let moved = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(url.lastPathComponent)
                .standardizedFileURL.resolvingSymlinksInPath()
            return MovieProjectLibrary.isAvailable(moved) ? moved : nil
        }
    }

    private static var override: String? {
        ProcessInfo.processInfo.environment["AIYOUMOVIE_PROJECT_HOME"].flatMap { $0.isEmpty ? nil : $0 }
    }

    static var hasProjectHomeOverride: Bool { override != nil }

    private static var home: URL {
        if let override {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
                .standardizedFileURL.resolvingSymlinksInPath()
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AIYOUMOVIE/Projects", isDirectory: true)
    }

    private static var index: URL { home.appendingPathComponent("ProjectLibrary.json", isDirectory: false) }
    private static var backupIndex: URL { home.appendingPathComponent(".ProjectLibrary.last-good.json", isDirectory: false) }
    private static var coverDirectory: URL { home.appendingPathComponent(".Covers", isDirectory: true) }

    private static func checkedName(_ name: String) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = CharacterSet(charactersIn: "/:").union(.controlCharacters)
        guard !name.isEmpty, !name.hasPrefix("."), name.utf8.count <= 220,
              name.rangeOfCharacter(from: invalid) == nil else {
            throw MovieProjectLibraryError.invalidName
        }
        return name
    }

    static func managedURL(named name: String) throws -> URL {
        let name = try checkedName(name)
        try createHome()
        let folder = home.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return folder.appendingPathComponent(name, isDirectory: false).appendingPathExtension("room")
    }

    static func importRecentProjects(_ urls: [URL]) throws {
        var records = try read()
        let before = records.count
        var knownPaths = Set(records.map { canonicalPath($0.url) })
        knownPaths.formUnion(records.compactMap { $0.resolve().map(canonicalPath) })
        for url in urls {
            let file = url.standardizedFileURL.resolvingSymlinksInPath()
            guard isAvailable(file), knownPaths.insert(canonicalPath(file)).inserted else { continue }
            records.append(Record(url: file))
        }
        if records.count > before {
            try write(records)
        } else if let data = try indexData(at: index), decodeIndex(data) != nil,
                  data != (try? Data(contentsOf: backupIndex)) {
            // Refresh recovery data even when this upgrade opens no new projects.
            try? data.write(to: backupIndex, options: .atomic)
        }
    }

    static func record(_ url: URL, openedAt: Date? = .now) throws {
        let file = url.standardizedFileURL.resolvingSymlinksInPath()
        guard isAvailable(file) else { return }
        var records = try read()
        let key = canonicalPath(file)
        if openedAt == nil, records.contains(where: { canonicalPath($0.url) == key }) { return }
        func matches(_ record: Record) -> Bool {
            record.path == file.path || record.resolve().map(canonicalPath) == key
        }
        let previous = records.first(where: matches)
        let lastOpened = openedAt ?? previous?.lastOpened
        records.removeAll(where: matches)
        records.append(Record(url: file, lastOpened: lastOpened, retaining: previous))
        try write(records)
    }

    static func displayName(for url: URL) -> String? {
        let key = canonicalPath(url)
        return (try? read())?.first(where: { matches($0, url: url, key: key) })?.displayName
    }

    static func legacyAgentPaths(for location: DocumentLocation) -> [URL] {
        ((try? read()) ?? []).compactMap { record in
            guard record.url != location.url, let path = Bookmark.resolve(record.bookmark),
                  location.matches(URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()) else { return nil }
            return record.url
        }
    }

    static func rename(_ entry: MovieProjectEntry, to name: String) throws {
        let name = try checkedName(name)
        try update(entry) { $0.displayName = name }
    }

    static func setCover(for entry: MovieProjectEntry, from selected: URL) async throws {
        guard let jpeg = await MovieProjectCover.normalizedJPEG(at: selected) else {
            throw MovieProjectLibraryError.invalidCover
        }
        let cover = UUID()
        let file = coverURL(cover)
        try FileManager.default.createDirectory(at: coverDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try jpeg.write(to: file, options: .atomic)
        do {
            let previous = try update(entry) { $0.cover = cover }
            if let previous { try? FileManager.default.removeItem(at: coverURL(previous)) }
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    static func restoreCover(for entry: MovieProjectEntry) throws {
        let previous = try update(entry) { $0.cover = nil }
        if let previous { try? FileManager.default.removeItem(at: coverURL(previous)) }
    }

    static func delete(_ entry: MovieProjectEntry) throws {
        let target = try resolve(entry)
        if let target {
            guard sameFile(target, as: entry.url), let identity = entry.fileIdentity,
                  DocumentLocation.Identity(target) == identity else {
                throw MovieProjectLibraryError.changed(entry.name)
            }
        } else if entry.isAvailable {
            throw MovieProjectLibraryError.changed(entry.name)
        }

        let records = try read()
        let referencedURL = target ?? entry.url
        let key = canonicalPath(referencedURL)
        let removed = records.filter { $0.path == entry.id || matches($0, url: referencedURL, key: key) }
        let removedPaths = Set(removed.map(\.path))
        // Write the index first so an unwritable index can't leave a half-deleted project.
        try write(records.filter { !removedPaths.contains($0.path) })
        if let target {
            do {
                guard isAvailable(target), let identity = entry.fileIdentity,
                      DocumentLocation.Identity(target) == identity else {
                    throw MovieProjectLibraryError.changed(entry.name)
                }
                try FileManager.default.trashItem(at: target, resultingItemURL: nil)
            } catch {
                try? write(records)
                throw error
            }
        }
        for cover in Set(removed.compactMap(\.cover)) {
            try? FileManager.default.removeItem(at: coverURL(cover))
        }
    }

    @discardableResult
    private static func update(_ entry: MovieProjectEntry, change: (inout Record) -> Void) throws -> UUID? {
        let resolved = try resolve(entry)
        let url = resolved ?? entry.url
        let key = canonicalPath(url)
        var records = try read()
        let existing = records.first(where: { $0.path == entry.id || matches($0, url: url, key: key) })
        guard resolved != nil || existing != nil else { throw MovieProjectLibraryError.changed(entry.name) }
        var record = existing ?? Record(url: url)
        let previous = record.cover
        change(&record)
        record.metadataChangedAt = .now
        records.removeAll { $0.path == entry.id || matches($0, url: url, key: key) }
        records.append(record)
        try write(records)
        return previous
    }

    static func entries() throws -> [MovieProjectEntry] {
        let records = try read()
        var entries: [String: MovieProjectEntry] = [:]
        for record in records {
            let resolved = record.resolve()
            let file = resolved ?? record.url
            let date = latestDate(of: record.metadataChangedAt, modificationDate(file)) ?? record.lastOpened
            let entry = MovieProjectEntry(id: record.path, url: file, isAvailable: resolved != nil,
                                          isManaged: isManaged(file), updatedAt: date,
                                          name: record.displayName ?? fallbackName(file),
                                          customCover: record.cover.map(coverURL),
                                          fileIdentity: resolved.flatMap { DocumentLocation.Identity($0) })
            let key = canonicalPath(file)
            if let other = entries[key], (other.updatedAt ?? .distantPast) >= (date ?? .distantPast) { continue }
            entries[key] = entry
        }
        for file in try managedFiles() {
            let key = canonicalPath(file)
            guard entries[key] == nil else { continue }
            entries[key] = MovieProjectEntry(id: file.path, url: file, isAvailable: true,
                                             isManaged: true, updatedAt: modificationDate(file),
                                             name: fallbackName(file), customCover: nil,
                                             fileIdentity: DocumentLocation.Identity(file))
        }
        return entries.values.sorted { first, second in
            let a = first.updatedAt ?? .distantPast
            let b = second.updatedAt ?? .distantPast
            if a != b { return a > b }
            return first.url.path.localizedStandardCompare(second.url.path) == .orderedAscending
        }
    }

    static func resolve(_ entry: MovieProjectEntry) throws -> URL? {
        if isAvailable(entry.url) { return entry.url }
        return try read().first(where: { $0.path == entry.id })?.resolve()
    }

    static func isAvailable(_ url: URL) -> Bool {
        guard EditorModel.isProjectFile(url), !url.pathComponents.contains(".Trash"), !url.pathComponents.contains(".Trashes") else {
            return false
        }
        return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    static func sameFile(_ url: URL, as other: URL) -> Bool {
        canonicalPath(url) == canonicalPath(other)
    }

    private static func matches(_ record: Record, url: URL, key: String) -> Bool {
        record.path == url.path || record.resolve().map(canonicalPath) == key
    }

    private static func fallbackName(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent }

    private static func coverURL(_ id: UUID) -> URL { coverDirectory.appendingPathComponent(id.uuidString + ".jpg") }

    private static func canonicalPath(_ url: URL) -> String {
        (try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) ?? url.standardizedFileURL.path
    }

    private static func isManaged(_ file: URL) -> Bool {
        let folder = file.deletingLastPathComponent()
        return sameFile(folder, as: home) ||
            (UUID(uuidString: folder.lastPathComponent) != nil && sameFile(folder.deletingLastPathComponent(), as: home))
    }

    private static func managedFiles() throws -> [URL] {
        let files = FileManager.default
        guard files.fileExists(atPath: home.path) else { return [] }
        let children = try files.contentsOfDirectory(at: home, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                      options: [.skipsHiddenFiles])
        let projects = children.filter(isAvailable)
        return projects + children.flatMap { folder -> [URL] in
            guard UUID(uuidString: folder.lastPathComponent) != nil,
                  let type = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  type.isDirectory == true, type.isSymbolicLink != true else { return [] }
            let documents = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                                                           options: [.skipsHiddenFiles])
            return (documents ?? []).filter(isAvailable)
        }
    }

    private static func modificationDate(_ file: URL) -> Date? {
        try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    private static func latestDate(of opened: Date?, _ modified: Date?) -> Date? {
        if let opened, let modified { return max(opened, modified) }
        return opened ?? modified
    }

    private static func indexData(at file: URL) throws -> Data? {
        do {
            return try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private static func decodeIndex(_ data: Data) -> [Record]? {
        try? JSONDecoder().decode([Record].self, from: data)
    }

    private static func read() throws -> [Record] {
        for file in [index, backupIndex] {
            if let data = try indexData(at: file), let records = decodeIndex(data) {
                return records
            }
        }
        // Folder discovery can still show projects even if neither index is usable.
        return []
    }

    private static func write(_ records: [Record]) throws {
        try createHome()
        let data = try JSONEncoder().encode(records)
        if let original = try indexData(at: index), decodeIndex(original) == nil {
            let damagedIndex = home.appendingPathComponent(".ProjectLibrary.damaged-\(UUID().uuidString).json")
            try original.write(to: damagedIndex, options: .withoutOverwriting)
        }
        try data.write(to: index, options: .atomic)
        try? data.write(to: backupIndex, options: .atomic)
    }

    private static func createHome() throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }
}
