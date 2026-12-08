import SwiftUI
import AppKit
import UniformTypeIdentifiers

@MainActor
struct MovieProjectsView: View {
    @ObservedObject var workspace: Workspace
    let onOpen: () -> Void
    let onContinue: () -> Void

    @State private var showsCreateProject = false
    @State private var renaming: MovieProjectEntry?
    @State private var operationError: String?
    @State private var coverRefresh = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                if MovieProjectLibrary.hasProjectHomeOverride {
                    Text(MovieLanguage.text("当前窗口使用独立示例项目库。", "This window is using a separate sample project library."))
                        .font(.callout)
                        .foregroundStyle(MovieProjectSurface.secondary)
                }
                if let error = workspace.projectLibraryError {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(Theme.alert)
                }
                if workspace.projectEntries.isEmpty { emptyProjects } else { projectList }
            }
            .frame(maxWidth: 1160)
            .padding(.horizontal, 36)
            .padding(.vertical, 34)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .background { MovieProjectSurface() }
        .environment(\.colorScheme, .dark)
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
        .sheet(isPresented: $showsCreateProject) {
            MovieProjectNameSheet(
                title: MovieLanguage.text("新建项目", "New Project"),
                submitTitle: MovieLanguage.text("创建", "Create"),
                submitIdentifier: "movieProjectConfirmCreate"
            ) { name in
                try workspace.createProject(named: name)
                showsCreateProject = false
                onOpen()
            }
        }
        .sheet(item: $renaming) { entry in
            MovieProjectNameSheet(
                title: MovieLanguage.text("重命名项目", "Rename Project"),
                submitTitle: MovieLanguage.text("保存", "Save"),
                submitIdentifier: "movieProjectConfirmRename",
                initialName: entry.name
            ) { name in
                try workspace.renameProject(entry, to: name)
                renaming = nil
            }
        }
        .alert(MovieLanguage.text("项目操作失败", "Project action failed"), isPresented: Binding(
            get: { operationError != nil }, set: { if !$0 { operationError = nil } }
        )) {
            Button(MovieLanguage.text("好", "OK"), role: .cancel) { operationError = nil }
        } message: {
            Text(operationError ?? "")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 23) {
            Button(action: onContinue) {
                Label(MovieLanguage.text("返回剪辑台", "Back to Editor"), systemImage: "chevron.left")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MovieProjectSurface.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("movieProjectsContinue")

            HStack(alignment: .center, spacing: 10) {
                Text(MovieLanguage.text("项目", "Projects"))
                    .font(.system(size: 34, weight: .semibold))
                    .tracking(-0.6)
                    .foregroundStyle(MovieProjectSurface.primary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
                Button(action: refresh) {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 22)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(MovieLanguage.text("刷新项目列表", "Refresh projects"))
                .help(MovieLanguage.text("刷新项目列表", "Refresh projects"))

                Button(action: openFile) {
                    Label(MovieLanguage.text("打开项目", "Open Project"), systemImage: "folder")
                }
                .buttonStyle(.bordered)
                .disabled(!workspace.projectsCanChange)
                .accessibilityIdentifier("movieProjectsOpenFile")

                Button {
                    showsCreateProject = true
                } label: {
                    Label(MovieLanguage.text("新建项目", "New Project"), systemImage: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(hex: 0x24201A))
                        .padding(.horizontal, 13)
                        .frame(height: 28)
                        .background(Color(hex: 0xECC78B), in: Capsule())
                }
                .buttonStyle(.plain)
                .opacity(workspace.projectsCanChange ? 1 : 0.42)
                .disabled(!workspace.projectsCanChange)
                .accessibilityIdentifier("movieProjectsCreate")
            }
            .controlSize(.large)
        }
    }

    private var emptyProjects: some View {
        VStack(spacing: 11) {
            Image(systemName: "film.stack")
                .font(.system(size: 27, weight: .light))
                .foregroundStyle(MovieProjectSurface.secondary)
                .accessibilityHidden(true)
            Text(MovieLanguage.text("暂无项目", "No Projects Yet"))
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(MovieProjectSurface.primary)
            Text(MovieLanguage.text("新建项目，或打开已有的剪辑工程。", "Create a project or open an existing editing file."))
                .font(.callout)
                .foregroundStyle(MovieProjectSurface.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 54)
        .background(Color(hex: 0x272B2F), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.11)))
    }

    private var projectList: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 215, maximum: 300), spacing: 16, alignment: .top)],
                  alignment: .leading, spacing: 16) {
            ForEach(workspace.projectEntries) { entry in
                MovieProjectCard(entry: entry, canChange: workspace.projectsCanChange, refresh: coverRefresh) {
                    do {
                        try workspace.openProjectLibrary(entry)
                        onOpen()
                    } catch { operationError = error.localizedDescription }
                } rename: {
                    renaming = entry
                } pickCover: {
                    setCover(entry)
                } restoreCover: {
                    do { try workspace.restoreProjectCover(entry) }
                    catch { operationError = error.localizedDescription }
                } delete: {
                    confirmDelete(entry)
                }
            }
        }
    }

    private func refresh() {
        workspace.refreshProjectLibrary()
        coverRefresh &+= 1
    }

    private func setCover(_ entry: MovieProjectEntry) {
        let picker = NSOpenPanel()
        picker.title = MovieLanguage.text("设置项目封面", "Set Project Cover")
        picker.allowedContentTypes = [.image]
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        guard picker.runModal() == .OK, let file = picker.url else { return }
        Task {
            do { try await workspace.setProjectCover(entry, from: file) }
            catch { operationError = error.localizedDescription }
        }
    }

    private func confirmDelete(_ entry: MovieProjectEntry) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = MovieLanguage.text("删除项目“\(entry.name)”？", "Delete “\(entry.name)”?")
        alert.informativeText = entry.isAvailable
            ? MovieLanguage.text("工程文件将移到废纸篓。原始素材和已导出的文件会保留。",
                                 "The project file will move to the Trash. Original media and exported files will be kept.")
            : MovieLanguage.text("此工程的文件不可用。删除后会从项目列表移除此记录，原始素材和已导出的文件会保留。",
                                 "The project file is unavailable. This removes its listing and keeps original media and exported files.")
        let cancel = alert.addButton(withTitle: MovieLanguage.text("取消", "Cancel"))
        cancel.setAccessibilityIdentifier("movieProjectCancelDelete")
        let delete = alert.addButton(withTitle: MovieLanguage.text("删除项目", "Delete Project"))
        delete.hasDestructiveAction = true
        delete.keyEquivalent = ""
        delete.setAccessibilityIdentifier("movieProjectConfirmDelete")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do { try workspace.deleteProject(entry) }
        catch { operationError = error.localizedDescription }
    }

    private func openFile() {
        let picker = NSOpenPanel()
        picker.title = MovieLanguage.text("打开项目", "Open Project")
        picker.allowedContentTypes = EditorModel.projectExtensions.compactMap { UTType(filenameExtension: $0) }
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        if picker.runModal() == .OK, let file = picker.url {
            do {
                try workspace.openProjectFile(file)
                onOpen()
            } catch { operationError = error.localizedDescription }
        }
    }
}

private struct MovieProjectSurface: View {
    static let primary = Color(hex: 0xF3F2F0)
    static let secondary = Color(hex: 0xB0B7C0)

    var body: some View {
        LinearGradient(colors: [Color(hex: 0x282C30), Color(hex: 0x1D2023), Color(hex: 0x181B1E)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay { MovieProjectBrushing() }
            .ignoresSafeArea()
    }
}

private struct MovieProjectBrushing: View {
    var body: some View {
        Canvas { context, size in
            for line in 0..<Int(size.height / 3) {
                let y = Double(line * 3) + 0.5
                let tint: Color = line.isMultiple(of: 2) ? .white : .black
                let opacity = 0.014 + Double((line * 17) % 11) / 850
                let path = Path { path in
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                }
                context.stroke(path, with: .color(tint.opacity(opacity)), lineWidth: 1)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct MovieProjectCard: View {
    let entry: MovieProjectEntry
    let canChange: Bool
    let refresh: Int
    let open: () -> Void
    let rename: () -> Void
    let pickCover: () -> Void
    let restoreCover: () -> Void
    let delete: () -> Void

    @State private var hovered = false
    @State private var image: CGImage?

    private struct CoverRequest: Hashable {
        let project: URL
        let modified: Date?
        let cover: URL?
        let refresh: Int
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10)
        ZStack(alignment: .bottomTrailing) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 0) {
                    cover
                    VStack(alignment: .leading, spacing: 5) {
                        Text(entry.name)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(MovieProjectSurface.primary)
                            .lineLimit(1)
                            .accessibilityIdentifier("movieProjectCardName")
                        timestamp
                    }
                    .padding(.leading, 13)
                    .padding(.trailing, 45)
                    .frame(maxWidth: .infinity, minHeight: 63, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!entry.isAvailable || !canChange)
            .accessibilityIdentifier("movieProjectCard")

            Menu {
                Button(MovieLanguage.text("重命名", "Rename…"), action: rename)
                    .accessibilityIdentifier("movieProjectRename")
                Button(MovieLanguage.text("设置封面", "Set Cover…"), action: pickCover)
                    .accessibilityIdentifier("movieProjectSetCover")
                Button(MovieLanguage.text("恢复自动封面", "Restore Automatic Cover"), action: restoreCover)
                    .disabled(entry.customCover == nil)
                    .accessibilityIdentifier("movieProjectRestoreCover")
                Divider()
                Button(MovieLanguage.text("删除项目", "Delete Project"), role: .destructive, action: delete)
                    .accessibilityIdentifier("movieProjectDelete")
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 24, height: 26)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .foregroundStyle(MovieProjectSurface.primary)
            .padding(.trailing, 8)
            .padding(.bottom, 17)
            .disabled(!canChange)
            .accessibilityLabel(MovieLanguage.text("项目操作", "Project actions"))
            .accessibilityIdentifier("movieProjectActions")
        }
        .background {
            LinearGradient(colors: [Color(hex: hovered ? 0x3B4249 : 0x373C42),
                                    Color(hex: hovered ? 0x30363D : 0x25292E)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay { MovieProjectBrushing() }
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(
                LinearGradient(colors: [.white.opacity(hovered ? 0.30 : 0.19), .white.opacity(0.06)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            .allowsHitTesting(false)
        }
        .onHover { hovered = $0 }
        .task(id: CoverRequest(project: entry.url, modified: entry.updatedAt, cover: entry.customCover, refresh: refresh)) {
            let result = await MovieProjectCover.image(for: entry)
            if !Task.isCancelled { image = result }
        }
    }

    private var cover: some View {
        Color(hex: 0x1E2227)
            .aspectRatio(16.0 / 9, contentMode: .fit)
            .overlay {
                if let image {
                    GeometryReader { geometry in
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                    }
                } else {
                    Image(systemName: "film")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(Color(hex: 0x858D97))
                }
            }
            .accessibilityHidden(true)
    }

    @ViewBuilder private var timestamp: some View {
        if !entry.isAvailable {
            Label(MovieLanguage.text("文件不可用", "File unavailable"), systemImage: "exclamationmark.circle")
                .font(.system(size: 11))
                .foregroundStyle(MovieProjectSurface.secondary)
        } else if let date = entry.updatedAt {
            Text(date, format: .dateTime.year().month().day().hour().minute().locale(MovieLanguage.current.locale))
                .font(.system(size: 11))
                .foregroundStyle(MovieProjectSurface.secondary)
                .lineLimit(1)
        }
    }
}

@MainActor
private struct MovieProjectNameSheet: View {
    let title: String
    let submitTitle: String
    let submitIdentifier: String
    let save: (String) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var error: String?
    @FocusState private var nameFocused: Bool

    init(title: String, submitTitle: String, submitIdentifier: String, initialName: String = "",
         save: @escaping (String) throws -> Void) {
        self.title = title
        self.submitTitle = submitTitle
        self.submitIdentifier = submitIdentifier
        self.save = save
        _name = State(initialValue: initialName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.title2.bold())
            TextField(MovieLanguage.text("项目名称", "Project name"), text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .accessibilityIdentifier("movieProjectName")
            if let error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(Theme.alert)
            }
            HStack(spacing: 8) {
                Spacer()
                Button(MovieLanguage.text("取消", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(submitTitle) {
                    do { try save(name) } catch { self.error = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier(submitIdentifier)
            }
        }
        .padding(22)
        .frame(width: 380)
        .onAppear { nameFocused = true }
    }
}
