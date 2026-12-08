import AppKit
import Foundation

/// Tests real native documents without adding test projects to the user's project index.
@MainActor
enum MovieProjectSaveTest {
    private static var started = false

    static func runIfRequested(_ workspace: Workspace) async {
        let args = CommandLine.arguments
        guard !started, let option = args.firstIndex(of: "--movie-project-test"), args.indices.contains(option + 1) else { return }
        started = true
        let directory = URL(fileURLWithPath: args[option + 1], isDirectory: true)
        do {
            guard MovieProjectLibrary.hasProjectHomeOverride else { throw MovieAgentError("An isolated project home is required.") }
            let defaults = UserDefaults.standard
            var options = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
            options[EditorModel.autosaveKey] = true
            defaults.setVolatileDomain(options, forName: UserDefaults.argumentDomain)

            let managed = try workspace.createProject(named: "项目保存验证")
            guard let file = managed.fileURL else { throw MovieAgentError("New project has no document.") }
            try require(disk(file).width == managed.project.width, "New project did not exist on disk immediately.")
            let start = ContinuousClock.now
            managed.setSequence(width: 720, height: 1280)
            try await waitForFile(file, width: 720)
            let autosave = start.duration(to: .now).components

            managed.beginMovieExecution(duration: 5)
            managed.live(autoCommit: false, movieBatch: true) { $0.width = 960 }
            try await Task.sleep(for: .milliseconds(620))
            let diskWidthDuringEdit = try disk(file).width
            managed.commitLive(movieBatch: true)
            managed.endMovieExecution()
            try require(diskWidthDuringEdit == 720, "An intermediate batch state reached the project file.")
            try await waitForFile(file, width: 960)

            workspace.close(managed)
            workspace.refreshProjectLibrary()
            guard let entry = workspace.projectEntries.first(where: { $0.url == file }),
                  entry.isManaged, entry.isAvailable else { throw MovieAgentError("Managed project disappeared from the list.") }
            try workspace.openProjectLibrary(entry)
            try require(workspace.active.project.width == 960, "Reopening did not recover the committed edit.")

            let external = directory.appendingPathComponent("Existing.room")
            try JSONEncoder().encode(SavedDocument(project: Project())).write(to: external, options: .withoutOverwriting)
            try workspace.openProjectFile(external)
            workspace.active.setSequence(width: 1280, height: 720)
            try await waitForFile(external, width: 1280)
            try require(workspace.active.fileURL?.standardizedFileURL == external.standardizedFileURL,
                        "An existing project was moved.")
            workspace.refreshProjectLibrary()
            try require(workspace.projectEntries.contains { $0.url == external && !$0.isManaged && $0.isAvailable },
                        "The external project was absent from the list.")
            let original = try Data(contentsOf: external)
            guard let externalEntry = workspace.projectEntries.first(where: { $0.url == external }) else {
                throw MovieAgentError("The external project could not be renamed.")
            }
            try workspace.renameProject(externalEntry, to: "项目显示名验证")
            let renamed = try Data(contentsOf: external)
            try require(workspace.active.title == "项目显示名验证" && workspace.active.fileURL == external
                        && renamed == original, "Display rename changed project identity or did not refresh its title.")
            workspace.close(workspace.active)
            try workspace.openProjectFile(external)
            try require(workspace.active.title == "项目显示名验证" && workspace.active.fileURL == external,
                        "Display rename did not survive reopening.")
            let coverTest = try await verifyCovers(workspace, directory: directory)
            try verifyAgentIdentity(directory: directory)
            try verifyLibraryRecovery(managed: file, external: external, directory: directory)

            options.removeValue(forKey: MovieLanguage.storageKey)
            defaults.setVolatileDomain(options, forName: UserDefaults.argumentDomain)
            let alternate = MovieLanguage.current == .chinese ? MovieLanguage.english : .chinese
            options[MovieLanguage.storageKey] = alternate.rawValue
            defaults.setVolatileDomain(options, forName: UserDefaults.argumentDomain)
            try require(MovieLanguage.current == alternate, "The interface language preference was ignored.")

            let report: [String: Any] = ["managedReopened": true, "externalSavedInPlace": true,
                "stableDisplayRename": true, "coverTest": coverTest, "isolatedAgentDocuments": true,
                "savedCommittedBatchOnly": true, "recoveredProjectLibrary": true,
                "languagePreference": MovieLanguage.current.rawValue,
                "firstSaveSeconds": Double(autosave.seconds) + Double(autosave.attoseconds) / 1e18]
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                .write(to: directory.appendingPathComponent("project-result.json"), options: .atomic)
            print("MOVIE PROJECT TEST OK")
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("MOVIE PROJECT TEST FAILED: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func verifyLibraryRecovery(managed: URL, external: URL, directory: URL) throws {
        let files = FileManager.default
        let home = managed.deletingLastPathComponent().deletingLastPathComponent()
        let index = home.appendingPathComponent("ProjectLibrary.json")
        let backup = home.appendingPathComponent(".ProjectLibrary.last-good.json")
        let legacy = home.appendingPathComponent("Legacy.room")
        let recent = directory.appendingPathComponent("Previously opened.room")
        let offline = directory.appendingPathComponent("Offline.room")
        let room = try JSONEncoder().encode(SavedDocument(project: Project()))
        for file in [legacy, recent, offline] {
            try room.write(to: file, options: .withoutOverwriting)
        }
        try MovieProjectLibrary.record(offline)
        try files.moveItem(at: offline, to: directory.appendingPathComponent("Offline.unavailable"))

        // Upgrading with a pre-existing index must still import older registered files.
        try files.removeItem(at: backup)
        try MovieProjectLibrary.importRecentProjects([])
        let firstBackup = try Data(contentsOf: backup)
        try require(firstBackup == Data(contentsOf: index), "An unchanged old index was not backed up.")
        try MovieProjectLibrary.importRecentProjects([external, recent])
        try MovieProjectLibrary.importRecentProjects([external, recent])

        try files.removeItem(at: index)
        var entries = try MovieProjectLibrary.entries()
        try require(entries.filter { $0.url == recent }.count == 1, "An older recent project was missing or duplicated.")
        try require(entries.contains { $0.url == external && $0.name == "项目显示名验证" },
                    "The missing index dropped an external project or its name.")
        try require(entries.contains { $0.url == offline && !$0.isAvailable }, "An unavailable project was dropped.")
        try require(entries.contains { $0.url == legacy && $0.isManaged }, "A project in the library root was missed.")

        let invalid = Data("{".utf8)
        try invalid.write(to: index, options: .atomic)
        entries = try MovieProjectLibrary.entries()
        guard let restored = entries.first(where: { $0.url == recent }) else {
            throw MovieAgentError("A damaged index masked the valid backup.")
        }
        try MovieProjectLibrary.rename(restored, to: "Recovered project")
        let archived = try files.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".ProjectLibrary.damaged-") }
        try require(archived.contains { (try? Data(contentsOf: $0)) == invalid }, "Repair overwrote the damaged index.")
        let repaired = try Data(contentsOf: index)
        try require(repaired == Data(contentsOf: backup), "Repair did not make a new recovery index.")

        try files.removeItem(at: backup)
        try invalid.write(to: index, options: .atomic)
        entries = try MovieProjectLibrary.entries()
        try require(entries.contains { $0.url == managed } && entries.contains { $0.url == legacy },
                    "A damaged index without backup hid projects on disk.")
        try repaired.write(to: index, options: .atomic)
        try repaired.write(to: backup, options: .atomic)
    }

    private static func verifyAgentIdentity(directory: URL) throws {
        let original = directory.appendingPathComponent("Agent Original.room")
        let fork = directory.appendingPathComponent("Agent Save As.room")
        let moved = directory.appendingPathComponent("Agent Renamed.room")
        let cloned = directory.appendingPathComponent("Agent Finder Copy.room")
        let files = FileManager.default
        let defaults = UserDefaults.standard
        let legacyID = UUID()
        let legacySessionKey = MovieAgent.legacySessionKey(for: original)
        let legacyWorkbenchKey = MovieProjectAgentIdentity.legacyWorkbenchKey(original)
        defaults.set(legacyID.uuidString, forKey: legacyWorkbenchKey)
        defaults.set("fixture-previous-session", forKey: legacySessionKey)
        defer {
            defaults.removeObject(forKey: legacySessionKey)
            defaults.removeObject(forKey: legacyWorkbenchKey)
            defaults.removeObject(forKey: MovieAgent.sessionKey(for: legacyID))
        }
        try JSONEncoder().encode(SavedDocument(project: Project())).write(to: original, options: .withoutOverwriting)

        let editor = EditorModel(slot: UUID().uuidString, background: true)
        editor.open(url: original)
        try require(editor.fileURL == original && editor.agentDocumentID == legacyID,
                    "A legacy workspace lost its original identity.")
        try require(defaults.string(forKey: MovieAgent.sessionKey(for: legacyID)) == "fixture-previous-session",
                    "The existing legacy conversation was not retained.")
        let previousAgent = editor.movieAgent
        editor.saveForTest(to: original)
        editor.saveForTest(to: fork)
        let copyID = editor.agentDocumentID
        try require(editor.fileURL == fork && copyID != legacyID && editor.movieAgent !== previousAgent,
                    "Save As reused the original workbench.")
        try require(defaults.string(forKey: MovieAgent.sessionKey(for: copyID)) == nil,
                    "Save As copied the private conversation into the new project.")

        try files.moveItem(at: original, to: moved)
        try files.copyItem(at: moved, to: cloned)
        let reopened = EditorModel(slot: UUID().uuidString, background: true)
        reopened.open(url: moved)
        try require(reopened.fileURL == moved && reopened.agentDocumentID == legacyID,
                    "The moved project did not recover its workbench.")
        try require(defaults.string(forKey: MovieAgent.sessionKey(for: legacyID)) == "fixture-previous-session",
                    "Moving the original dropped the original conversation.")
        reopened.open(url: cloned)
        let cloneID = reopened.agentDocumentID
        try require(reopened.fileURL == cloned && cloneID != legacyID && cloneID != copyID,
                    "A Finder copy claimed the original workbench.")
        reopened.open(url: cloned)
        try require(reopened.agentDocumentID == cloneID, "Reopening the same Finder copy created a new workspace each time.")
        reopened.open(url: fork)
        try require(reopened.agentDocumentID == copyID, "Save As did not persist the new workbench identity.")
    }

    private static func verifyCovers(_ workspace: Workspace, directory: URL) async throws -> String {
        let first = directory.appendingPathComponent("cover-first.mov")
        let second = directory.appendingPathComponent("cover-second.mov")
        let image = directory.appendingPathComponent("cover-custom.png")
        let files = FileManager.default
        guard [first, second, image].allSatisfy({ files.fileExists(atPath: $0.path) }) else { return "fixtures not supplied" }
        let unavailable = directory.appendingPathComponent("cover-missing.mov")
        let fixture = directory.appendingPathComponent("Cover.room")
        var project = Project()
        project.assets = [unavailable, first, second].map {
            MediaAsset(path: $0.path, name: $0.lastPathComponent, kind: .video,
                       duration: 1, width: 320, height: 180, fps: 30, hasAudio: false)
        }
        try JSONEncoder().encode(SavedDocument(project: project)).write(to: fixture, options: .withoutOverwriting)
        try MovieProjectLibrary.record(fixture)
        workspace.refreshProjectLibrary()
        func entry() throws -> MovieProjectEntry {
            guard let entry = workspace.projectEntries.first(where: { $0.url == fixture }) else {
                throw MovieAgentError("The cover project was absent from the list.")
            }
            return entry
        }
        guard let automatic = await MovieProjectCover.image(for: try entry()) else {
            throw MovieAgentError("Automatic cover did not skip the missing first media file.")
        }
        let autoColor = dominantChannels(automatic)
        try require(automatic.height > automatic.width && autoColor[0] > 200 && autoColor[2] < 60,
                    "Automatic cover was not the rotated first frame of the first usable video.")

        let selected = directory.appendingPathComponent("selected cover.png")
        try files.copyItem(at: image, to: selected)
        try await workspace.setProjectCover(try entry(), from: selected)
        try files.removeItem(at: selected)
        try MovieProjectLibrary.record(fixture)
        workspace.refreshProjectLibrary()
        let customEntry = try entry()
        guard let customURL = customEntry.customCover,
              let custom = await MovieProjectCover.image(for: customEntry) else {
            throw MovieAgentError("The saved independent cover did not reopen.")
        }
        let customColor = dominantChannels(custom)
        try require(max(custom.width, custom.height) <= 960 && customColor[1] > 200 && customColor[0] < 60,
                    "The normalized custom image did not take priority.")

        try workspace.restoreProjectCover(customEntry)
        let restored = try entry()
        try require(restored.customCover == nil && !files.fileExists(atPath: customURL.path),
                    "Restoring automatic mode left the custom cover in place.")
        guard let restoredImage = await MovieProjectCover.image(for: restored) else {
            throw MovieAgentError("Automatic cover did not return.")
        }
        let restoredColor = dominantChannels(restoredImage)
        try require(restoredColor[0] > 200 && restoredColor[2] < 60, "Restoring automatic mode did not show the original first frame.")
        return "rotated first frame, missing media fallback, custom copy, restoration"
    }

    private static func dominantChannels(_ image: CGImage) -> [UInt8] {
        var pixel = [UInt8](repeating: 0, count: 4)
        pixel.withUnsafeMutableBytes { bytes in
            let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                    bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return pixel
    }

    private static func disk(_ url: URL) throws -> Project {
        try JSONDecoder().decode(SavedDocument.self, from: Data(contentsOf: url)).project
    }

    private static func waitForFile(_ url: URL, width: Int) async throws {
        for _ in 0..<35 {
            if try disk(url).width == width { return }
            try await Task.sleep(for: .milliseconds(55))
        }
        throw MovieAgentError("The project edit did not reach disk.")
    }

    private static func require(_ value: Bool, _ reason: String) throws {
        if !value { throw MovieAgentError(reason) }
    }
}
