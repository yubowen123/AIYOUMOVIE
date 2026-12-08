import CryptoKit
import Foundation

/// Binds a workbench across document moves while separating copied documents.
@MainActor
enum MovieProjectAgentIdentity {
    private static var locationPrefix: String {
        "movie.document-location." + digest(MovieAgent.support.standardizedFileURL.resolvingSymlinksInPath().path) + "."
    }

    static func legacyWorkbenchKey(_ url: URL) -> String {
        let path = MovieAgent.support.resolvingSymlinksInPath().path + "\n" + url.resolvingSymlinksInPath().path
        return "movie.workbench." + digest(path)
    }

    static func resolve(_ savedID: UUID?, location: DocumentLocation, previousURL: URL? = nil) -> UUID {
        let urls = [location.url] + [previousURL].compactMap { $0 } + MovieProjectLibrary.legacyAgentPaths(for: location)
        let defaults = UserDefaults.standard
        let legacyIDs = urls.compactMap { defaults.string(forKey: legacyWorkbenchKey($0)).flatMap(UUID.init(uuidString:)) }
        let prefix = locationPrefix
        func storedLocation(_ id: UUID) -> DocumentLocation? {
            defaults.data(forKey: prefix + id.uuidString).flatMap { try? JSONDecoder().decode(DocumentLocation.self, from: $0) }
        }
        func owns(_ id: UUID, fromDocument: Bool = false) -> Bool {
            guard let stored = storedLocation(id) else { return true }
            if stored.matches(location.url) { return true }
            // A safe-save can replace the inode before a pending preferences update reaches disk.
            return fromDocument && stored.url == location.url && stored.resolve() == nil
        }

        let id: UUID
        if let savedID, owns(savedID, fromDocument: true) {
            id = savedID
        } else if let legacy = legacyIDs.first(where: { owns($0) }) {
            id = legacy
        } else if let existing = defaults.dictionaryRepresentation().keys.lazy.filter({ $0.hasPrefix(prefix) })
            .compactMap({ UUID(uuidString: String($0.dropFirst(prefix.count))) })
            .first(where: { storedLocation($0)?.matches(location.url) == true }) {
            id = existing
        } else {
            id = UUID()
        }

        if savedID == nil {
            let sessionKey = MovieAgent.sessionKey(for: id)
            let migratedKey = sessionKey + ".legacy-checked"
            // Resetting a conversation must not resurrect the same legacy session on the next open.
            if !defaults.bool(forKey: migratedKey) {
                if defaults.string(forKey: sessionKey) == nil {
                    for url in urls {
                        let previous = defaults.string(forKey: legacyWorkbenchKey(url)).flatMap(UUID.init(uuidString:))
                        guard previous == nil || previous == id,
                              let session = defaults.string(forKey: MovieAgent.legacySessionKey(for: url)) else { continue }
                        defaults.set(session, forKey: sessionKey)
                        break
                    }
                }
                defaults.set(true, forKey: migratedKey)
            }
        }
        bind(id, to: location)
        return id
    }

    static func bind(_ id: UUID, to: DocumentLocation) {
        guard to.matches(to.url), let data = try? JSONEncoder().encode(to) else { return }
        UserDefaults.standard.set(data, forKey: locationPrefix + id.uuidString)
        // The alias supports reopening older documents before they have been saved in this version.
        UserDefaults.standard.set(id.uuidString, forKey: legacyWorkbenchKey(to.url))
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
