import SwiftUI
import AppKit
import Combine

/// The projects open in the window, one to a tab. Only the tab in front plays, rebuilds and talks to the
/// AI apps; the others are paused with their player let go, so a tab behind costs next to nothing.
@MainActor
final class Workspace: ObservableObject {
    static let shared = Workspace()

    @Published private(set) var tabs: [EditorModel]
    @Published private(set) var active: EditorModel
    @Published private(set) var projectEntries: [MovieProjectEntry] = []
    @Published private(set) var projectLibraryError: String?
    @Published private(set) var projectOpenedRevision = 0
    /// The tab in front's changes are passed on, so the menus (which read it) stay current.
    private var activeWatch: AnyCancellable?
    private var documentWatches: [ObjectIdentifier: AnyCancellable] = [:]

    private static let tabsKey = "tabSlots"
    private static let activeKey = "activeTab"
    /// Isolated launches open one bootstrap tab and leave the standard application preferences alone.
    private let persists: Bool
    private let tracksProjects: Bool

    private init() {
        let args = CommandLine.arguments
        let isolated = args.contains("--open") || args.contains("--selftest") || args.contains("--agent-smoke")
            || args.contains("--agent-plan-test") || MovieProjectLibrary.hasProjectHomeOverride
        persists = !isolated
        tracksProjects = persists || MovieProjectLibrary.hasProjectHomeOverride
        var slots = persists ? (UserDefaults.standard.stringArray(forKey: Self.tabsKey) ?? [""]) : [""]
        if slots.isEmpty { slots = [""] }
        let front = persists ? (slots.firstIndex(of: UserDefaults.standard.string(forKey: Self.activeKey) ?? "") ?? 0) : 0
        let models = slots.enumerated().map { EditorModel(slot: $0.element, background: $0.offset != front) }
        tabs = models
        active = models[front]
        watchActive()
        if persists {
            do { try MovieProjectLibrary.importRecentProjects(NSDocumentController.shared.recentDocumentURLs) }
            catch { projectLibraryError = error.localizedDescription }
        }
        if tracksProjects {
            for model in models {
                if let path = model.openPath {
                    do { try MovieProjectLibrary.record(URL(fileURLWithPath: path), openedAt: nil) }
                    catch { projectLibraryError = error.localizedDescription }
                }
                watchDocument(model)
            }
            refreshProjectLibrary()
        }
    }

    /// While Magic works on the tab in front, it stays in front.
    private var locked: Bool { MagicState.shared.stage != nil || MagicShow.isRunning || active.agentToolRunning || active.movieExecutionActive }
    var projectsCanChange: Bool { MovieActivation.shared.permits(.projects) && !locked }

    private func watchActive() {
        activeWatch = active.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    private func remember() {
        guard persists else { return }
        UserDefaults.standard.set(tabs.map(\.slot), forKey: Self.tabsKey)
        UserDefaults.standard.set(active.slot, forKey: Self.activeKey)
    }

    func refreshProjectLibrary() {
        guard MovieActivation.shared.permits(.projects), tracksProjects else { return }
        do {
            projectEntries = try MovieProjectLibrary.entries()
            let names = Dictionary(projectEntries.map { ($0.url.path, $0.name) }, uniquingKeysWith: { first, _ in first })
            for model in tabs {
                let path = model.fileURL?.path ?? model.openPath
                model.useMovieProjectName(path.flatMap { names[$0] })
            }
            projectLibraryError = nil
        } catch {
            projectLibraryError = error.localizedDescription
        }
    }

    func renameProject(_ entry: MovieProjectEntry, to name: String) throws {
        try MovieActivation.shared.require(.projects)
        guard !locked else { throw MovieProjectLibraryError.busy }
        try MovieProjectLibrary.rename(entry, to: name)
        refreshProjectLibrary()
    }

    func setProjectCover(_ entry: MovieProjectEntry, from url: URL) async throws {
        try MovieActivation.shared.require(.projects)
        guard !locked else { throw MovieProjectLibraryError.busy }
        try await MovieProjectLibrary.setCover(for: entry, from: url)
        refreshProjectLibrary()
    }

    func restoreProjectCover(_ entry: MovieProjectEntry) throws {
        try MovieActivation.shared.require(.projects)
        guard !locked else { throw MovieProjectLibraryError.busy }
        try MovieProjectLibrary.restoreCover(for: entry)
        refreshProjectLibrary()
    }

    func deleteProject(_ entry: MovieProjectEntry) throws {
        try MovieActivation.shared.require(.projects)
        guard !locked else { throw MovieProjectLibraryError.busy }
        let matching = tabs.filter { $0.belongsToProjectBeingDeleted(entry) }
        guard !matching.contains(where: { $0.agentToolRunning || $0.movieExecutionActive }) else {
            throw MovieProjectLibraryError.busy
        }
        defer { refreshProjectLibrary() }
        try MovieProjectLibrary.delete(entry)
        for model in matching { model.discardDeletedProject() }
        if !matching.isEmpty { removeTabs(matching) }
        for model in tabs { model.refreshRecentProjects() }
    }

    private func rememberProject(_ url: URL) {
        guard tracksProjects else { return }
        do {
            try MovieProjectLibrary.record(url)
            refreshProjectLibrary()
        } catch {
            projectLibraryError = error.localizedDescription
        }
    }

    private func watchDocument(_ model: EditorModel) {
        guard tracksProjects else { return }
        documentWatches[ObjectIdentifier(model)] = model.$fileURL.removeDuplicates().sink { [weak self] url in
            guard let url else { return }
            MainActor.assumeIsolated { self?.rememberProject(url) }
        }
    }

    // MARK: Switching

    func select(_ model: EditorModel) {
        guard MovieActivation.shared.permits(.projects), model !== active,
              tabs.contains(where: { $0 === model }), !locked else { return }
        if NSApp.keyWindow?.firstResponder is NSText { NSApp.keyWindow?.makeFirstResponder(nil) }
        active.suspend()
        active = model
        model.resume()
        watchActive()
        AppDelegate.shared?.model = model
        remember()
    }

    func selectNext() { step(1) }
    func selectPrevious() { step(-1) }

    private func step(_ by: Int) {
        guard tabs.count > 1, let i = tabs.firstIndex(where: { $0 === active }) else { return }
        select(tabs[(i + by + tabs.count) % tabs.count])
    }

    // MARK: Opening and closing

    /// A new managed project. Test launches can still request an isolated blank tab.
    func newTab() {
        guard projectsCanChange else { return }
        guard tracksProjects else {
            insertAndSelect(makeUnboundTab())
            return
        }
        do { try createProject(named: MovieLanguage.text("未命名项目", "Untitled")) }
        catch { active.saveError = error.localizedDescription }
    }

    @discardableResult
    func createProject(named name: String) throws -> EditorModel {
        try MovieActivation.shared.require(.projects)
        guard !locked else { throw MovieProjectLibraryError.busy }
        active.restoreIfNeeded()
        let model = active.isBlank ? active : makeUnboundTab()
        let url = try MovieProjectLibrary.managedURL(named: name)
        try model.createProjectFile(at: url)
        if model !== active { insertAndSelect(model) }
        projectOpenedRevision += 1
        return model
    }

    func openProjectLibrary(_ entry: MovieProjectEntry) throws {
        try MovieActivation.shared.require(.projects)
        guard let url = try MovieProjectLibrary.resolve(entry) else {
            refreshProjectLibrary()
            throw MovieProjectLibraryError.unavailable(entry.url)
        }
        try openProjectFile(url)
    }

    private func makeUnboundTab() -> EditorModel {
        EditorModel(slot: UUID().uuidString, background: true)
    }

    private func insertAndSelect(_ model: EditorModel) {
        let at = (tabs.firstIndex { $0 === active } ?? tabs.count - 1) + 1
        tabs.insert(model, at: at)
        watchDocument(model)
        select(model)
    }

    /// Opens a project: in front if it's already open, else in the tab in front when that's empty, else in a new tab.
    func open(_ url: URL) {
        guard !locked else { return }
        do { try openProjectFile(url) }
        catch { active.importError = error.localizedDescription }
    }

    func openProjectFile(_ location: URL) throws {
        try MovieActivation.shared.require(.projects)
        guard !locked else { throw MovieProjectLibraryError.busy }
        let url = location.standardizedFileURL.resolvingSymlinksInPath()
        guard MovieProjectLibrary.isAvailable(url) else { throw MovieProjectLibraryError.unavailable(location) }
        if let open = tabs.first(where: { model in
            model.openPath.map { MovieProjectLibrary.sameFile(URL(fileURLWithPath: $0), as: url) } == true
        }) {
            open.restoreIfNeeded()
            guard let openedURL = open.fileURL, MovieProjectLibrary.sameFile(openedURL, as: url) else {
                throw MovieProjectLibraryError.unreadable(location)
            }
            select(open)
            rememberProject(url)
            projectOpenedRevision += 1
            return
        }
        active.restoreIfNeeded()
        let model = active.isBlank ? active : makeUnboundTab()
        model.open(url: url)
        guard let openedURL = model.fileURL, MovieProjectLibrary.sameFile(openedURL, as: url) else {
            model.importError = nil
            throw MovieProjectLibraryError.unreadable(location)
        }
        if model !== active { insertAndSelect(model) }
        projectOpenedRevision += 1
    }

    /// Files opened from Finder or dropped on the Dock icon. Projects open in tabs; media goes into the tab in
    /// front, or, for files that opened Editroom, into a new tab unless the one in front is empty.
    func openFromOutside(_ urls: [URL], atLaunch: Bool) {
        Task {
            // What the tab in front had open is reopened first, so it's known whether it's empty.
            for _ in 0..<150 where active.needsRestore { try? await Task.sleep(nanoseconds: 20_000_000) }
            guard MovieActivation.shared.permits(.projects) else { return }
            for url in urls where EditorModel.isProjectFile(url) { open(url) }
            let media = urls.filter { !EditorModel.isProjectFile($0) }
            if !media.isEmpty {
                if atLaunch, !active.isBlank { newTab() }
                active.importFiles(media)
            }
            NSApp.activate()
        }
    }

    /// Closes a tab, asking first about unsaved work as closing the project would. The last tab stays, with its
    /// project closed and an empty Untitled one in its place.
    func close(_ model: EditorModel) {
        if tabs.count == 1 {
            guard !locked else { return }
            model.closeProject()
            return
        }
        guard tabs.contains(where: { $0 === model }), !model.agentToolRunning, !(locked && model === active) else { return }
        // Unsaved work in it is put in front before asking about it.
        model.restoreIfNeeded()
        if model.isDirty { select(model) }
        guard model.confirmDiscard() else { return }
        model.disconnectMovieAgent()
        model.suspend()
        model.forgetSlot()
        removeTabs([model])
    }

    private func removeTabs(_ models: [EditorModel]) {
        let removed = Set(models.map { ObjectIdentifier($0) })
        let activeIndex = tabs.firstIndex(where: { $0 === active }) ?? 0
        let wasActive = removed.contains(ObjectIdentifier(active))
        for id in removed { documentWatches.removeValue(forKey: id) }
        tabs.removeAll { removed.contains(ObjectIdentifier($0)) }
        if tabs.isEmpty {
            let blank = makeUnboundTab()
            tabs.append(blank)
            watchDocument(blank)
        }
        if wasActive {
            let next = tabs[min(activeIndex, tabs.count - 1)]
            active = next
            next.resume()
            watchActive()
            AppDelegate.shared?.model = next
        }
        remember()
    }

    /// ⌘W: closes the window in front (Settings, About), or with the editor in front, its tab.
    func closeActive() {
        if let window = NSApp.keyWindow, window.identifier?.rawValue.hasPrefix("main") != true {
            // A sheet on the editor (Export) isn't closed this way; anything else in front is.
            if window.sheetParent == nil, window.styleMask.contains(.closable) { window.performClose(nil) }
            return
        }
        close(active)
    }

    /// Close Tab does something: there's another tab, or a project in this one.
    var canClose: Bool { tabs.count > 1 || !active.isBlank }

    func closeOthers(than model: EditorModel) {
        for other in tabs where other !== model { close(other) }
    }

    // MARK: Quitting

    /// Each tab with unsaved changes that need saving asks, in front, before Editroom quits.
    func confirmQuit() -> Bool {
        for model in [active] + tabs.filter({ $0 !== active }) {
            if !EditorModel.autosaves, model.isDirty { select(model) }
            guard model.confirmDiscard(quitting: true) else { return false }
        }
        return true
    }

    func autosaveAll() {
        for model in tabs {
            model.disconnectMovieAgent()
            model.autosaveNow()
        }
    }

    func pauseForActivation() {
        MagicThinking.cancelForActivation()
        MagicShow.cancelForActivation()
        for model in tabs {
            model.disconnectMovieAgent()
            if model.viewerOnly { model.toggleViewerFullScreen() }
            model.showExport = false
            for item in model.exports.items.reversed() where item.status == .waiting || item.status == .running {
                model.exports.cancel(item.id)
            }
            model.suspend()
            model.autosaveNow(showFailure: false)
        }
    }
}

/// The panels' sizes, the same in every tab.
@MainActor
final class PanelLayout: ObservableObject {
    static let shared = PanelLayout()
    @Published var libraryWidth: CGFloat = 252
    @Published var timelineHeight: CGFloat = 360
}
