import SwiftUI
import AppKit
import WebKit

struct ContentView: View {
    @ObservedObject var model: EditorModel
    let interfaceLanguage: MovieLanguage
    @ObservedObject private var layout = PanelLayout.shared
    @State private var dropTargeted = false
    /// While Magic works the editor is locked: nothing under the mouse reacts (hover, scrubbing).
    @ObservedObject private var magic = MagicState.shared
    private var locked: Bool { magic.stage != nil }
    /// A new theme rebuilds the editor's views, so every colour is read again.
    @ObservedObject private var themes = ThemeStore.shared

    var body: some View {
        GeometryReader { geo in
            let frame = geo.frame(in: .global)
            if model.viewerOnly {
                PreviewView(model: model)
            } else {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    LibraryView(model: model, media: model.media)
                        .frame(width: min(layout.libraryWidth, max(176, geo.size.width * 0.42)))
                        // `--library-width N` (testing): the Media panel that wide.
                        .onAppear {
                            let args = CommandLine.arguments
                            if let k = args.firstIndex(of: "--library-width"), args.count > k + 1, let w = Double(args[k + 1]) {
                                layout.libraryWidth = min(440, max(190, w))
                            }
                        }
                        .background(MagicAnchor(key: "library"))
                    Splitter(vertical: true) { x in
                        layout.libraryWidth = min(440, max(190, x - frame.minX))
                    }
                    .background(MagicAnchor(key: "movieViewSplitter"))
                    PreviewView(model: model)
                        .background(MagicAnchor(key: "agentTransport"))
                    if geo.size.width >= 725 {
                        Hairline(vertical: true)
                        InspectorView(model: model)
                            .frame(width: InspectorView.width)
                            .background(MagicAnchor(key: "inspector"))
                    }
                }
                .allowsHitTesting(!locked)
                Splitter(vertical: false) { y in
                    model.noteMovieViewInteraction()
                    layout.timelineHeight = min(max(200, geo.size.height - 240), max(170, frame.maxY - y))
                }
                .background(MagicAnchor(key: "movieTimelineSplitter"))
                TimelinePanel(model: model)
                    .background(MagicAnchor(key: "agentTimeline"))
                    .frame(height: min(layout.timelineHeight, max(170, geo.size.height - 240)))
                    .allowsHitTesting(!locked)
            }
            // A Media item being scrubbed when Magic starts lets the viewer go back.
            .onChange(of: locked) { _, now in if now { model.sourcePreview.clear() } }
            // A hairline under the title bar.
            .overlay(alignment: .top) { Hairline(solid: true) }
            }
        }
        .id(themes.look)
        .background(Theme.bg)
        // Files dropped anywhere the timeline or library doesn't handle them are imported.
        // It lights up the Media panel, where they go, rather than the whole window.
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            guard !model.movieExecutionActive else { return false }
            loadURLs(providers) { model.handleOpen($0) }
            return true
        }
        .onChange(of: dropTargeted) { _, on in model.importDropHover = on }
        // Files from other apps are caught here first, so they vanish into Media as they're dropped
        // (the drop above stays as a fallback).
        .overlay { WindowDropCatcher(model: model) }
        .preferredColorScheme(Theme.scheme)
        .environment(\.locale, interfaceLanguage.locale)
        .sheet(isPresented: $model.showExport) {
            ExportSheet(model: model)
        }
        .alert("Import", isPresented: Binding(get: { model.importError != nil }, set: { if !$0 { model.importError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.importError ?? "")
        }
        .alert("Couldn’t Save Project", isPresented: Binding(get: { model.saveError != nil }, set: { if !$0 { model.saveError = nil } })) {
            Button("Save As…") {
                Task { @MainActor in model.saveAs() }
            }
            Button("Later", role: .cancel) {}
        } message: {
            Text(model.saveError ?? "")
        }
        .onAppear {
            KeyCommands.install()
            AppDelegate.shared?.model = model
        }
    }
}

/// The window: the tab in front's editor under a title bar of tabs. A new tab in front builds the
/// editor again for its project; the title bar stays.
struct WindowRoot: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject private var themes = ThemeStore.shared
    @AppStorage("movieAgentDrawerWidth") private var drawerWidth = 485.0
    @AppStorage(MovieLanguage.storageKey) private var movieLanguage = MovieLanguage.chinese
    private let smoke = CommandLine.arguments.contains("--agent-smoke") || CommandLine.arguments.contains("--agent-plan-test")
    @State private var width: CGFloat = 1480
    @State private var drawerExpanded = false
    @GestureState private var draggedDrawerWidth: CGFloat?
    @State private var drawerDividerHovered = false
    @State private var agentOpen = CommandLine.arguments.contains("--agent-smoke") || CommandLine.arguments.contains("--show-agent") || CommandLine.arguments.contains("--agent-plan-test")
    @State private var projectsOpen = !CommandLine.arguments.contains(where: {
        ["--open", "--selftest", "--show-agent", "--agent-smoke", "--agent-plan-test"].contains($0)
    })

    private func toggleAgent() {
        withAnimation(.easeInOut(duration: 0.22)) { agentOpen.toggle() }
    }

    private let minDrawerWidth: CGFloat = 320
    private let dividerWidth: CGFloat = 12
    private let editorCoordinates = "movieEditorLayout"
    private var maxDrawerWidth: CGFloat { max(minDrawerWidth, width - 490 - dividerWidth) }

    private var currentDrawerWidth: CGFloat {
        if smoke { return width < 1250 ? 295 : 340 }
        if let draggedDrawerWidth { return draggedDrawerWidth }
        if drawerExpanded { return maxDrawerWidth }
        return boundedDrawerWidth(drawerWidth)
    }

    private func boundedDrawerWidth(_ proposed: CGFloat) -> CGFloat {
        min(maxDrawerWidth, max(minDrawerWidth, proposed))
    }

    var body: some View {
        let model = workspace.active
        Group {
            if projectsOpen {
                MovieProjectsView(workspace: workspace, onOpen: { projectsOpen = false }, onContinue: { projectsOpen = false })
            } else {
                editor(model)
            }
        }
            .environment(\.locale, movieLanguage.locale)
            .clipped()
            .task {
                await MovieProjectSaveTest.runIfRequested(workspace)
                await MoviePlanTest.runIfRequested(model)
                await MovieAgentSmoke.runIfRequested(model)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .onChange(of: workspace.projectOpenedRevision) { _, _ in projectsOpen = false }
            .onReceive(NotificationCenter.default.publisher(for: .movieConfigureAgentModels)) { notice in
                guard let model = notice.object as? EditorModel, workspace.active === model else { return }
                projectsOpen = false
                agentOpen = true
            }
            .toolbarBackground(Theme.panel, for: .windowToolbar)
            .toolbarBackground(.visible, for: .windowToolbar)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    HStack(spacing: 0) {
                        MovieWordmark()
                            .padding(.trailing, 12)
                        if !projectsOpen {
                            editorToolbar(model)
                        } else {
                            Spacer(minLength: 0)
                        }
                        SettingsLink {
                            Image(systemName: "gearshape")
                                .font(.system(size: 12, weight: .medium))
                                .frame(width: 28, height: 26)
                                .background(Theme.field, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, 8)
                        .help(MovieLanguage.text("设置", "Settings"))
                        .accessibilityLabel(MovieLanguage.text("设置", "Settings"))
                        .accessibilityIdentifier("movieSettings")
                    }
                    .frame(width: max(560, width - 104))
                    .id(themes.look)
                }
                .withoutGlass()
            }
    }

    private func editor(_ model: EditorModel) -> some View {
        HStack(spacing: 0) {
            ContentView(model: model, interfaceLanguage: movieLanguage)
                .id(ObjectIdentifier(model))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if agentOpen, !model.viewerOnly {
                drawerDivider(model)
                MovieAgentPanel(model: model, keyboardTest: smoke, isExpanded: drawerExpanded,
                                toggleExpand: {
                                    withAnimation(.easeInOut(duration: 0.18)) { drawerExpanded.toggle() }
                                }, close: toggleAgent)
                    .id(ObjectIdentifier(model.movieAgent))
                    .frame(width: currentDrawerWidth)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .coordinateSpace(name: editorCoordinates)
    }

    private func drawerDivider(_ model: EditorModel) -> some View {
        let label = MovieLanguage.text("调整 Agent 侧栏宽度", "Resize Agent Sidebar")
        let active = drawerDividerHovered || draggedDrawerWidth != nil
        return Rectangle()
            .fill(Theme.stroke)
            .frame(width: 1)
            .frame(width: dividerWidth)
            .frame(maxHeight: .infinity)
            .background(Theme.panel)
            .overlay {
                Capsule()
                    .fill(active ? Theme.accent : Theme.ink.opacity(0.22))
                    .frame(width: 3, height: 32)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onHover { inside in
                guard inside != drawerDividerHovered else { return }
                drawerDividerHovered = inside
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .onDisappear {
                if drawerDividerHovered { NSCursor.pop() }
                drawerDividerHovered = false
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named(editorCoordinates))
                    .updating($draggedDrawerWidth) { value, result, _ in
                        result = boundedDrawerWidth(width - value.location.x - dividerWidth / 2)
                    }
                    .onEnded { value in
                        drawerExpanded = false
                        drawerWidth = boundedDrawerWidth(width - value.location.x - dividerWidth / 2)
                        model.noteMovieViewInteraction()
                    }
            )
            .background(MagicAnchor(key: "movieDrawerDivider"))
            .help(label)
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityValue(String(Int(currentDrawerWidth)))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: resizeDrawer(by: 24, model: model)
                case .decrement: resizeDrawer(by: -24, model: model)
                @unknown default: break
                }
            }
            .accessibilityIdentifier("movieAgentDrawerResize")
    }

    private func resizeDrawer(by amount: CGFloat, model: EditorModel) {
        let target = boundedDrawerWidth(currentDrawerWidth + amount)
        drawerExpanded = false
        drawerWidth = target
        model.noteMovieViewInteraction()
    }

    @ViewBuilder private func editorToolbar(_ model: EditorModel) -> some View {
        Button {
            model.pause()
            model.autosaveNow(showFailure: false)
            projectsOpen = true
        } label: {
            Label(MovieLanguage.text("项目", "Projects"), systemImage: "folder")
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(Theme.field, in: Capsule())
        }
        .buttonStyle(.plain)
        .padding(.trailing, 8)
        .accessibilityIdentifier("movieProjectsHome")
        .disabled(model.movieExecutionActive || model.agentToolRunning || MagicShow.isRunning)
        Hairline(vertical: true).frame(height: 18).padding(.trailing, 12)
        TabStrip(workspace: workspace).padding(.trailing, 14)
        ExportProgressPill(queue: model.exports)
        MovieExecutionButton(isExecuting: model.movieExecutionActive).padding(.trailing, 8)
        PillButton(title: agentOpen ? MovieLanguage.text("收起 Agent", "Hide Agent") : "Agent",
                   prominent: agentOpen, action: toggleAgent)
            .padding(.trailing, 8)
            .background(MagicAnchor(key: "agentButton"))
            .accessibilityIdentifier("movieAgentToggle")
            .help(agentOpen ? MovieLanguage.text("收起剪辑 Agent", "Hide editing agent") : MovieLanguage.text("展开剪辑 Agent", "Show editing agent"))
        PillButton(title: MovieLanguage.text("导出", "Export"), prominent: true) {
            if !model.movieExecutionActive { model.showExport = true }
        }
        .disabled(model.movieExecutionActive)
        .background(MagicAnchor(key: "agentExport"))
        .help(MovieLanguage.text("导出", "Export") + " (\(ShortcutStore.shared.combos(.export).first?.display ?? "⌘E"))")
    }
}

private struct MovieWordmark: View {
    private static let mark = Bundle.main.url(forResource: "AIYOUBrandMark", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }

    var body: some View {
        HStack(spacing: 5) {
            if let mark = Self.mark {
                Image(nsImage: mark)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 31, height: 31)
                    .accessibilityHidden(true)
            }
            Text("AIYOUMOVIE")
                .font(.system(size: 12, weight: .bold))
                .tracking(0.45)
                .foregroundStyle(Theme.text)
                .fixedSize()
                .accessibilityIdentifier("movieProductName")
        }
        .fixedSize()
    }
}

/// Bare-key shortcuts (space, V, C, arrows…) that should work anywhere except while typing.
@MainActor
enum KeyCommands {
    private static var installed = false
    /// The editor window, where the bare-key shortcuts work.
    private static weak var editor: NSWindow?

    static func install() {
        guard !installed else { return }
        installed = true
        // Hand the Dock the icon directly rather than relying on its cache of this bundle path.
        if let icon = NSImage(named: "AppIcon") { NSApp.applicationIconImage = icon }
        DispatchQueue.main.async {
            for window in NSApp.windows where window.canBecomeMain {
                window.backgroundColor = Theme.NS.panel
                window.titlebarAppearsTransparent = true
            }
            ThemeStore.shared.apply()
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated {
                guard MovieActivation.shared.isActive else { return event }
                return handle(event, Workspace.shared.active) ? nil : event
            }
        }
    }

    private static func handle(_ e: NSEvent, _ model: EditorModel) -> Bool {
        guard let window = NSApp.keyWindow else { return false }
        let keys = ShortcutStore.shared
        // Settings is recording a shortcut: the key is for it.
        if keys.recording != nil { return false }
        // While the magic show runs, keys are handled by the show (any key skips to the end).
        if MagicShow.isRunning && !model.movieExecutionActive { return false }
        let combo = KeyCombo(event: e)
        if let view = window.firstResponder as? NSView,
           sequence(first: view, next: { $0.superview }).contains(where: { $0 is WKWebView }) {
            // Timeline shortcuts must not capture text, navigation or Undo inside DSH.
            if let combo, keys.isTypedMenuKey(combo) || keys.action(for: combo) == .undo || keys.action(for: combo) == .redo {
                window.sendEvent(e)
                return true
            }
            return false
        }
        if let responder = window.firstResponder, responder is NSText {
            // Plain keys that are also menu shortcuts (S, R, K, ⌫…) would be taken by the menu before the
            // text field sees them, so hand them straight to the window to be typed.
            if let combo, keys.isTypedMenuKey(combo) {
                window.sendEvent(e)
                return true
            }
            return false
        }
        // Only the editor window gets these; sheets, panels and Settings keep their keys. It's remembered from
        // the timeline, which the full-screen viewer takes out of the window.
        if let w = TimelineCanvas.current?.window { editor = w }
        guard editor === window, window.attachedSheet == nil, window.sheetParent == nil,
              !(window is NSPanel) else { return false }

        if e.keyCode == 53, e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            if model.viewerOnly { model.toggleViewerFullScreen(); return true }
            model.selection = []
            model.mediaSelection = []
            model.folderSelection = []
            model.incomingSelection = []
            model.tool = .move
            return true
        }
        guard let combo, let action = keys.action(for: combo) else { return false }
        // ⌘ shortcuts of menu items go to the menu, so it flashes.
        if action.inMenu, combo.command { return false }
        perform(action, model)
        return true
    }

    static func perform(_ a: ShortcutAction, _ model: EditorModel) {
        guard MovieActivation.shared.isActive else { return }
        if model.movieExecutionActive && !MovieExecutionInput.allows(a) { return }
        switch a {
        case .new: model.newProject()
        case .open: model.openProject()
        case .save: model.save()
        case .saveAs: model.saveAs()
        case .importMedia: model.showImportPanel()
        case .export: model.showExport = true
        case .newTab: Workspace.shared.newTab()
        case .closeTab: Workspace.shared.closeActive()
        case .previousTab: Workspace.shared.selectPrevious()
        case .nextTab: Workspace.shared.selectNext()
        case .undo: model.undo()
        case .redo: model.redo()
        case .playPause: model.togglePlay()
        case .stepBack: model.step(frames: -1)
        case .stepForward: model.step(frames: 1)
        case .previousEdit: model.jumpToEdit(forward: false)
        case .nextEdit: model.jumpToEdit(forward: true)
        case .goToStart: model.seek(to: 0)
        case .goToEnd: model.seek(to: model.project.duration)
        case .loop: model.loop.toggle()
        case .fullScreenViewer: model.toggleViewerFullScreen()
        case .selectTool: model.tool = .move
        case .cutTool: model.tool = .cut
        case .split: model.splitAtPlayhead()
        case .addDissolve: model.addTransitionAtPlayhead()
        case .detachAudio: model.detachAudio()
        case .duplicate: model.duplicateSelection()
        case .freezeFrame: model.freezeFrame()
        case .reverse: model.reverseSelection()
        case .copyGrade: model.copyGrade()
        case .pasteGrade: model.pasteGrade()
        case .delete: model.deleteSelected()
        case .rippleDelete: model.deleteSelected(ripple: true)
        case .rippleTrimStart: model.rippleTrim(head: true)
        case .rippleTrimEnd: model.rippleTrim(head: false)
        case .revealInMedia: model.revealInMedia()
        case .addText: model.addAtPlayhead(.text)
        case .addMarker: model.addMarker()
        case .setIn: model.setInPoint()
        case .setOut: model.setOutPoint()
        case .clearInOut: model.clearRange()
        case .zoomIn: model.zoom(by: 1.4)
        case .zoomOut: model.zoom(by: 1 / 1.4)
        case .zoomToFit: model.zoomToFit()
        case .snapping: model.snapping.toggle()
        case .sticky: model.sticky.toggle()
        case .skimming: model.skimming.toggle()
        case .audioScrubbing: model.audioScrub.toggle()
        }
    }
}

extension ToolbarContent {
    /// Opts a toolbar item out of the system's shared glass background where that exists.
    @ToolbarContentBuilder
    func withoutGlass() -> some ToolbarContent {
        if #available(macOS 26.0, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}
