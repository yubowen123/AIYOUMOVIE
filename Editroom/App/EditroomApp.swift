import SwiftUI

/// Receives files dropped on the Dock icon or opened with the app from Finder. They can arrive
/// before the editor exists, so they wait until it does.
final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var shared: AppDelegate?
    private var pending: [URL] = []
    /// Files dropped on the icon or opened from Finder while Editroom was quit: it starts on a new
    /// project with them, instead of reopening the last one.
    private(set) var openedAtLaunch = false
    private(set) var launching = true
    @MainActor private weak var workspace: Workspace?

    @MainActor weak var model: EditorModel? {
        didSet {
            guard MovieActivation.shared.isActive else { return }
            flush()
            if let model { MCPServer.shared.attach(model) }
        }
    }

    override init() {
        super.init()
        AppDelegate.shared = self
    }

    /// The very first time Editroom opens, its window fills the screen (less the menu bar and Dock).
    /// After that macOS remembers whatever size the person leaves it at.
    private func fillScreenOnFirstLaunch() {
        let key = "filledScreenOnFirstLaunch"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        var token: NSObjectProtocol?
        let fill: (NSWindow) -> Void = { window in
            guard !UserDefaults.standard.bool(forKey: key),
                  window.identifier?.rawValue.hasPrefix("main") == true,
                  let screen = window.screen ?? NSScreen.main else { return }
            window.setFrame(screen.visibleFrame, display: true, animate: false)
            UserDefaults.standard.set(true, forKey: key)
            if let token { NotificationCenter.default.removeObserver(token) }
        }
        token = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated { if let w = note.object as? NSWindow { fill(w) } }
        }
        DispatchQueue.main.async { NSApp.windows.forEach(fill) }
    }

    @objc private func openDocuments(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        guard let list = event.paramDescriptor(forKeyword: keyDirectObject) else { return }
        var urls: [URL] = []
        let count = list.numberOfItems
        // A single file can come as the item itself rather than a list of one.
        for i in 0..<max(count, 1) {
            let item = count > 0 ? list.atIndex(i + 1) : list
            if let url = item?.fileURLValue { urls.append(url) }
        }
        guard !urls.isEmpty else { return }
        application(NSApp, open: urls)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Files dropped on the Dock icon or opened from Finder once Editroom is running come here directly. Left to
        // SwiftUI, each one presented the window again, fading it out and back in. (Set after SwiftUI's own handler,
        // which replaces one set any earlier; files that open the app still arrive through it, as the window opens.)
        DispatchQueue.main.async {
            NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(self.openDocuments(_:withReply:)),
                                                         forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEOpenDocuments))
        }
        // Files that open the app arrive just before this; any after it are dropped on a running Editroom.
        DispatchQueue.main.async { self.launching = false }
        fillScreenOnFirstLaunch()
        // macOS adds Services to the app menu, and Writing Tools, AutoFill, Start Dictation and Emoji &
        // Symbols to the Edit menu. None of them help with editing video, so they come out once the menus
        // exist, and again whenever they're put back (SwiftUI rebuilds menus as commands change).
        DispatchQueue.main.async { MenuCleanup.removeExtras() }
        if CommandLine.arguments.contains("--dump-menu") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                for top in NSApp.mainMenu?.items ?? [] {
                    NSLog("MENU %@", top.title)
                    for i in top.submenu?.items ?? [] {
                        NSLog("MENU    %@ [%@ %lu] %@%@", i.title, i.keyEquivalent, i.keyEquivalentModifierMask.rawValue, i.action.map { NSStringFromSelector($0) } ?? "-", i.isEnabled ? "" : " (off)")
                    }
                }
            }
        }
        NotificationCenter.default.addObserver(forName: NSMenu.didAddItemNotification, object: nil, queue: .main) { note in
            // Tidied once SwiftUI has finished updating the menus, never in the middle of it.
            MainActor.assumeIsolated { MenuCleanup.scheduleTidy() }
        }
    }

    /// With Auto-save off, unsaved changes ask Save, Don't Save or Cancel before Editroom quits.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            if let workspace, MovieActivation.shared.isActive, !workspace.confirmQuit() { return .terminateCancel }
            guard MovieAgentRuntime.shared.hasBackgroundWork || MovieAppUpdates.shared.hasActiveDownload else { return .terminateNow }
            Task { @MainActor in
                MovieAppUpdates.shared.cancelDownload()
                await MovieAgentRuntime.shared.cancelBackgroundWorkAndWait()
                await MovieAppUpdates.shared.cancelDownloadAndWait()
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { workspace?.autosaveAll() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        MainActor.assumeIsolated { MovieActivation.shared.recheckWhileRunning() }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            if launching { openedAtLaunch = true }
            pending += urls
            flush()
        }
    }

    @MainActor private func flush() {
        guard let workspace, model != nil, MovieActivation.shared.isActive, !pending.isEmpty else { return }
        let urls = pending
        pending = []
        workspace.openFromOutside(urls, atLaunch: openedAtLaunch && !flushedOnce)
        flushedOnce = true
    }
    private var flushedOnce = false

    @MainActor func gateDidUnlock(_ workspace: Workspace) {
        guard MovieActivation.shared.isActive else { return }
        self.workspace = workspace
        workspace.active.resume()
        model = workspace.active
    }

    @MainActor func gateDidLock() {
        model = nil
        workspace?.pauseForActivation()
        MovieAgentRuntime.shared.cancelInstallation()
        MovieAgentRuntime.shared.cancelCloudSkillsUpdate()
        MovieAppUpdates.shared.cancelDownload()
        MCPServer.shared.detach()
        for window in NSApp.windows {
            if let sheet = window.attachedSheet {
                window.endSheet(sheet, returnCode: .cancel)
                sheet.orderOut(nil)
            }
            if window.identifier?.rawValue == "Settings" ||
                window.identifier?.rawValue.hasPrefix("com_apple_SwiftUI_Settings") == true {
                window.orderOut(nil)
            }
        }
    }
}

/// Takes macOS's extra menu items back out, found by what they do rather than their titles so it holds in
/// any language, then tidies the separators they leave behind.
@MainActor
enum MenuCleanup {
    private static var tidyPending = false

    /// One tidy of the whole menu bar after the current round of menu changes.
    static func scheduleTidy() {
        guard !tidyPending else { return }
        tidyPending = true
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                tidyPending = false
                removeExtras()
            }
        }
    }

    static func removeExtras() {
        for top in NSApp.mainMenu?.items ?? [] {
            if let menu = top.submenu { removeExtras(in: menu) }
        }
    }

    static func removeExtras(in menu: NSMenu) {
        menu.items.filter(isExtra).forEach(menu.removeItem)
        // macOS adds Enter Full Screen to the end of View; it gets a line of its own above it.
        if let i = menu.items.firstIndex(where: { $0.action == #selector(NSWindow.toggleFullScreen(_:)) }),
           i > 0, !menu.items[i - 1].isSeparatorItem {
            menu.insertItem(.separator(), at: i)
        }
        // No separator at either end of a menu, or two in a row.
        while menu.items.last?.isSeparatorItem == true { menu.removeItem(at: menu.items.count - 1) }
        while menu.items.first?.isSeparatorItem == true { menu.removeItem(at: 0) }
        for i in stride(from: menu.items.count - 1, to: 0, by: -1) where menu.items[i].isSeparatorItem && menu.items[i - 1].isSeparatorItem {
            menu.removeItem(at: i)
        }
    }

    private static func isExtra(_ item: NSMenuItem) -> Bool {
        // Close and ⌘W are gone: there's one editor window, and ⌘Q quits.
        let actions: Set<String> = ["startDictation:", "orderFrontCharacterPalette:", "performClose:", "closeAll:"]
        let identifiers: Set<String> = ["__NSTextViewContextSubmenuIdentifierWritingTools", "_NSMenuItemAutoFillIdentifier",
                                        "_NSMenuItemLegacyWritingToolsSeparatorIdentifier"]
        if let services = NSApp.servicesMenu, item.submenu === services { return true }
        return item.identifier.map { identifiers.contains($0.rawValue) } == true
            || item.action.map { actions.contains(NSStringFromSelector($0)) } == true
    }
}

/// Displays the app version and credits for the native editor and its media tools.
enum AboutPanel {
    @MainActor static func show() {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style,
        ]
        let credits = NSMutableAttributedString()
        func add(_ text: String, link: String? = nil) {
            var attributes = base
            if let link { attributes[.link] = URL(string: link) }
            credits.append(NSAttributedString(string: text, attributes: attributes))
        }
        add("Built on ")
        add("Editroom", link: "https://github.com/robbietilton/Editroom")
        add(" (MIT). Uses ")
        add("FFmpeg", link: "https://ffmpeg.org")
        add(", licensed under the ")
        add("LGPL 2.1", link: "https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html")
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
        NSApp.activate()
        // Links in the text's own colour (white in Dark, black in Light), underlined, not the system blue.
        func textViews(_ view: NSView) -> [NSTextView] { view.subviews.flatMap { ($0 as? NSTextView).map { [$0] } ?? textViews($0) } }
        for window in NSApp.windows {
            for text in textViews(window.contentView ?? NSView()) where text.string == credits.string {
                text.linkTextAttributes = [.foregroundColor: NSColor.labelColor, .underlineStyle: NSUnderlineStyle.single.rawValue,
                                           .cursor: NSCursor.pointingHand]
            }
        }
    }
}

@main
struct AIYOUMovieApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var activation = MovieActivation.shared
    @AppStorage(MovieLanguage.storageKey) private var movieLanguage = MovieLanguage.chinese

    init() {
        // The bridge can answer a handshake while closed, but editing goes through the gated editor.
        MCPBridge.runIfRequested()
    }

    var body: some Scene {
        Window("AIYOUMOVIE", id: "main") {
            Group {
                if activation.isActive {
                    ActivatedMovieWindow(delegate: delegate)
                } else {
                    MovieActivationView(activation: activation)
                }
            }
                .frame(minWidth: 1080, minHeight: 680)
                .task { activation.startOnLaunch() }
        }
        .defaultSize(width: 1480, height: 940)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(MovieLanguage.text("关于 AIYOUMOVIE", "About AIYOUMOVIE")) { AboutPanel.show() }
                if activation.isActive {
                    if let account = activation.account {
                        Text(account)
                    }
                    Button(MovieLanguage.text("退出 AIYOU 账号", "Sign Out of AIYOU")) { activation.signOut() }
                        .accessibilityIdentifier("movieActivationSignOut")
                }
            }
            if activation.isActive {
                MovieEditorCommands(workspace: Workspace.shared)
            } else {
                CommandGroup(replacing: .newItem) {}
                CommandGroup(replacing: .appSettings) {}
            }
        }
        Settings {
            if activation.isActive {
                SettingsView(workspace: Workspace.shared).environment(\.locale, movieLanguage.locale)
            } else {
                MovieActivationView(activation: activation)
            }
        }
    }
}

private struct ActivatedMovieWindow: View {
    let delegate: AppDelegate
    @StateObject private var workspace = Workspace.shared
    @State private var startedDiagnostics = false

    var body: some View {
        WindowRoot(workspace: workspace)
            .onAppear {
                delegate.gateDidUnlock(workspace)
                guard !startedDiagnostics else { return }
                startedDiagnostics = true
                SelfTest.runIfRequested()
                FormatCheck.runIfRequested()
            }
    }
}

private struct MovieEditorCommands: Commands {
    @ObservedObject var workspace: Workspace
    @ObservedObject private var keys = ShortcutStore.shared
    @AppStorage(MovieLanguage.storageKey) private var movieLanguage = MovieLanguage.chinese
    /// The project in front is the target of the native menu commands.
    private var model: EditorModel { workspace.active }

    var body: some Commands {
            CommandGroup(replacing: .newItem) {
                Button(MovieLanguage.text("新建项目", "New")) { model.newProject() }.keyboardShortcut(keys.menu(.new))
                Button(MovieLanguage.text("新建标签页", "New Tab")) { workspace.newTab() }.keyboardShortcut(keys.menu(.newTab))
                Button(MovieLanguage.text("打开…", "Open…")) { model.openProject() }.keyboardShortcut(keys.menu(.open))
                Menu(MovieLanguage.text("打开最近项目", "Open Recent")) {
                    ForEach(model.recentProjects, id: \.self) { url in
                        Button(url.deletingPathExtension().lastPathComponent) { model.openRecent(url) }
                    }
                    if !model.recentProjects.isEmpty { Divider() }
                    Button(MovieLanguage.text("清空记录", "Clear Menu")) { model.clearRecents() }
                        .disabled(model.recentProjects.isEmpty)
                }
                Divider()
                // Always on: with Settings in front it closes Settings.
                Button(MovieLanguage.text("关闭标签页", "Close Tab")) { workspace.closeActive() }.keyboardShortcut(keys.menu(.closeTab))
                Button(MovieLanguage.text("保存", "Save")) { model.save() }.keyboardShortcut(keys.menu(.save))
                Button(MovieLanguage.text("另存为…", "Save As…")) { model.saveAs() }.keyboardShortcut(keys.menu(.saveAs))
                Divider()
                Button(MovieLanguage.text("导入素材…", "Import Media…")) { model.showImportPanel() }.keyboardShortcut(keys.menu(.importMedia))
                Button(MovieLanguage.text("导出…", "Export…")) {
                    if !model.movieExecutionActive { model.showExport = true }
                }.keyboardShortcut(keys.menu(.export))
            }
            CommandGroup(replacing: .undoRedo) {
                Button(MovieLanguage.text("撤销", "Undo")) { model.undo() }.keyboardShortcut(keys.menu(.undo))
                Button(MovieLanguage.text("重做", "Redo")) { model.redo() }.keyboardShortcut(keys.menu(.redo))
            }
            CommandMenu(MovieLanguage.text("片段", "Clip")) {
                Button(MovieLanguage.text("在播放头切割", "Split at Playhead")) { model.splitAtPlayhead() }.keyboardShortcut(keys.menu(.split))
                Button(MovieLanguage.text("添加叠化", "Add Dissolve")) { model.addTransitionAtPlayhead() }.keyboardShortcut(keys.menu(.addDissolve))
                    .disabled(!model.canAddDissolve)
                Button(MovieLanguage.text("均衡音量", "Even Out Audio Levels")) { model.evenOutLevels() }
                Button(MovieLanguage.text("分离音频", "Detach Audio")) { model.detachAudio() }.keyboardShortcut(keys.menu(.detachAudio))
                    .disabled(!model.selectionIsLinked)
                Button(MovieLanguage.text("复制片段", "Duplicate")) { model.duplicateSelection() }.keyboardShortcut(keys.menu(.duplicate))
                    .disabled(!model.canDuplicate)
                Button(MovieLanguage.text("定格", "Freeze Frame")) { model.freezeFrame() }.keyboardShortcut(keys.menu(.freezeFrame))
                    .disabled(!model.canFreezeFrame)
                Button(MovieLanguage.text("倒放", "Reverse")) { model.reverseSelection() }.keyboardShortcut(keys.menu(.reverse))
                    .disabled(!model.canReverse)
                Divider()
                Button(MovieLanguage.text("复制调色", "Copy Grade")) { model.copyGrade() }
                    .keyboardShortcut(keys.menu(.copyGrade))
                    .disabled(!model.canCopyGrade)
                Button(MovieLanguage.text("粘贴调色", "Paste Grade")) { model.pasteGrade() }
                    .keyboardShortcut(keys.menu(.pasteGrade))
                    .disabled(!model.canPasteGrade)
                Divider()
                Button(MovieLanguage.text("序列匹配片段", "Match Sequence to Clip")) { if let a = model.matchableAsset { model.matchSequence(to: a) } }
                    .disabled(model.matchableAsset.map { model.sequenceMatches($0) } ?? true)
                Button(MovieLanguage.text("在素材库中显示", "Reveal in Media")) { model.revealInMedia() }.keyboardShortcut(keys.menu(.revealInMedia))
                    .disabled(model.revealableAsset == nil)
                Divider()
                Button(MovieLanguage.text("删除", "Delete")) { model.deleteSelected() }.keyboardShortcut(keys.menu(.delete))
                    .disabled(!model.canDeleteSelected)
                Button(MovieLanguage.text("波纹删除", "Ripple Delete")) { model.deleteSelected(ripple: true) }.keyboardShortcut(keys.menu(.rippleDelete))
                    .disabled(!model.canDeleteSelected)
                Button(MovieLanguage.text("波纹修剪起点到播放头", "Ripple Trim Start to Playhead")) { model.rippleTrim(head: true) }.keyboardShortcut(keys.menu(.rippleTrimStart))
                    .disabled(!model.canRippleTrim)
                Button(MovieLanguage.text("波纹修剪终点到播放头", "Ripple Trim End to Playhead")) { model.rippleTrim(head: false) }.keyboardShortcut(keys.menu(.rippleTrimEnd))
                    .disabled(!model.canRippleTrim)
                Button(MovieLanguage.text("消除所有间隙", "Close All Gaps")) { model.closeAllGaps() }
                Divider()
                Button(MovieLanguage.text("添加文字", "Add Text")) { model.addAtPlayhead(.text) }.keyboardShortcut(keys.menu(.addText))
                Button(MovieLanguage.text("添加色块", "Add Solid")) { model.addAtPlayhead(.solid) }
                Button(model.captionsMenuTitle) { model.captionsFromMenu() }
                    .disabled(!model.canCaption)
                Divider()
                Button(MovieLanguage.text("添加视频轨", "Add Video Track")) { model.addTrack(.video) }
                Button(MovieLanguage.text("添加音频轨", "Add Audio Track")) { model.addTrack(.audio) }
            }
            // Plain-key shortcuts (M, I, O, ⇧X) are run by the editor window first (KeyCommands), and
            // typed as text in a text field.
            CommandMenu(MovieLanguage.text("标记", "Mark")) {
                Button(MovieLanguage.text("添加标记", "Add Marker")) { model.addMarker() }.keyboardShortcut(keys.menu(.addMarker))
                Button(MovieLanguage.text("清除所有标记", "Clear All Markers")) { model.clearMarkers() }
                    .disabled((model.project.markers ?? []).isEmpty)
                Divider()
                Button(MovieLanguage.text("设置入点", "Set In")) { model.setInPoint() }.keyboardShortcut(keys.menu(.setIn))
                Button(MovieLanguage.text("设置出点", "Set Out")) { model.setOutPoint() }.keyboardShortcut(keys.menu(.setOut))
                Button(MovieLanguage.text("清除入点和出点", "Clear In and Out")) { model.clearRange() }.keyboardShortcut(keys.menu(.clearInOut))
                    .disabled(model.project.inPoint == nil && model.project.outPoint == nil)
            }
            CommandGroup(after: .toolbar) {
                Button(MovieLanguage.text("放大时间线", "Zoom In")) { model.zoom(by: 1.4) }.keyboardShortcut(keys.menu(.zoomIn))
                Button(MovieLanguage.text("缩小时间线", "Zoom Out")) { model.zoom(by: 1 / 1.4) }.keyboardShortcut(keys.menu(.zoomOut))
                Button(MovieLanguage.text("缩放至完整时间线", "Zoom to Fit")) { model.zoomToFit() }.keyboardShortcut(keys.menu(.zoomToFit))
                Divider()
                // The timeline toolbar's toggles, in the same order, ticked when on. Typing in a text
                // field keeps these single keys (see KeyCommands); macOS puts Enter Full Screen after
                // them, and MenuCleanup keeps a line above it.
                Toggle(MovieLanguage.text("胶片缩略图", "Filmstrips"), isOn: bind(\.thumbnails))
                Toggle(MovieLanguage.text("吸附", "Snapping"), isOn: bind(\.snapping)).keyboardShortcut(keys.menu(.snapping))
                Toggle(MovieLanguage.text("联动边缘", "Sticky Edges"), isOn: bind(\.sticky)).keyboardShortcut(keys.menu(.sticky))
                Toggle(MovieLanguage.text("掠读", "Skimming"), isOn: bind(\.skimming)).keyboardShortcut(keys.menu(.skimming))
                Toggle(MovieLanguage.text("掠读音频", "Audio Scrubbing"), isOn: bind(\.audioScrub)).keyboardShortcut(keys.menu(.audioScrubbing))
            }
            CommandGroup(before: .windowArrangement) {
                Button(MovieLanguage.text("上一个标签页", "Show Previous Tab")) { workspace.selectPrevious() }.keyboardShortcut(keys.menu(.previousTab))
                    .disabled(workspace.tabs.count < 2)
                Button(MovieLanguage.text("下一个标签页", "Show Next Tab")) { workspace.selectNext() }.keyboardShortcut(keys.menu(.nextTab))
                    .disabled(workspace.tabs.count < 2)
                Divider()
            }
    }

    private func bind(_ key: ReferenceWritableKeyPath<EditorModel, Bool>) -> Binding<Bool> {
        let model = model
        return Binding(get: { model[keyPath: key] }, set: { model[keyPath: key] = $0 })
    }
}
