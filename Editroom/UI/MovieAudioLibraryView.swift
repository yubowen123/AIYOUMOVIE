import AVFoundation
import SwiftUI

struct MovieAudioLibraryView: View {
    @ObservedObject var model: EditorModel
    @ObservedObject private var themes = ThemeStore.shared
    @Environment(\.dismiss) private var dismiss
    @StateObject private var playback = MovieAudioPreviewPlayer()

    private enum Tab: String, CaseIterable, Identifiable {
        case bgm, sfx, downloaded
        var id: Self { self }
        var kind: MovieAudioAsset.Kind? { MovieAudioAsset.Kind(rawValue: rawValue) }
        var label: String {
            switch self {
            case .bgm: MovieLanguage.text("BGM", "Music")
            case .sfx: MovieLanguage.text("音效", "Sound Effects")
            case .downloaded: MovieLanguage.text("已下载", "Downloaded")
            }
        }
    }

    @State private var tab = Tab.bgm
    @State private var query = ""
    @State private var category = ""
    @State private var curated: [MovieAudioAsset] = []
    @State private var local: [MovieAudioLibrary.Local] = []
    @State private var online: [MovieAudioAsset]?
    @State private var selected: Set<String> = []
    @State private var focused: MovieAudioAsset?
    @State private var searchTask: Task<Void, Never>?
    @State private var batchTask: Task<Void, Never>?
    @State private var downloading: String?
    @State private var rowErrors: [String: String] = [:]
    @State private var message: String?
    @State private var isImporting = false

    private let audio = MovieAudioLibrary.shared
    private var downloaded: Set<String> { Set(local.map { $0.asset.id }) }
    private var candidates: [MovieAudioAsset] {
        let input = tab == .downloaded ? local.map(\.asset) : (online ?? curated)
        return input.filter { tab.kind == nil || $0.kind == tab.kind }
    }
    private var rows: [MovieAudioAsset] {
        candidates.filter { (category.isEmpty || $0.category == category) && (online != nil || $0.matches(query)) }
    }
    private var selectedRows: [MovieAudioAsset] { rows.filter { selected.contains($0.id) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 22).padding(.vertical, 18)
            Divider()
            controls
                .padding(.horizontal, 22).padding(.vertical, 12)
            Divider()
            HStack(spacing: 0) {
                results
                Divider()
                detail.frame(width: 244)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
                .padding(.horizontal, 22).padding(.vertical, 13)
        }
        .frame(width: 854, height: 564)
        .background(Theme.panel)
        .foregroundStyle(Theme.text)
        .task {
            do { curated = try await audio.catalog() }
            catch { message = error.localizedDescription }
            local = await audio.library()
        }
        .onChange(of: tab) {
            selected.removeAll()
            focused = nil
            category = ""
            searchTask?.cancel()
            searchTask = nil
            online = nil
            playback.stop()
            message = nil
        }
        .onChange(of: query) {
            searchTask?.cancel()
            searchTask = nil
            online = nil
            selected.removeAll()
        }
        .onDisappear {
            playback.stop()
            searchTask?.cancel()
            batchTask?.cancel()
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform")
                .font(.system(size: 19, weight: .semibold)).foregroundStyle(Theme.accent)
            Text(MovieLanguage.text("BGM 与音效库", "Music & Sound Effects"))
                .font(.system(size: 20, weight: .semibold))
            Spacer()
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.system(size: 12, weight: .semibold)).frame(width: 27, height: 27)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(MovieLanguage.text("关闭音频库", "Close audio library"))
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Picker(MovieLanguage.text("音频类型", "Audio type"), selection: $tab) {
                    ForEach(Tab.allCases) { option in Text(option.label).tag(option) }
                }
                .labelsHidden().pickerStyle(.segmented)
                .frame(width: 294)
                Spacer()
                if let online {
                    Button(MovieLanguage.text("返回精选", "Back to curated")) {
                        self.online = nil
                        category = ""
                        selected.removeAll()
                        focused = nil
                        if online.isEmpty { message = nil }
                    }
                }
                Text(online != nil ? "Wikimedia Commons" :
                        (tab == .downloaded ? MovieLanguage.text("本机音频", "Local audio") :
                            MovieLanguage.text("GitHub 精选", "From GitHub")))
                .font(.caption.weight(.medium)).foregroundStyle(Theme.textDim)
            }
            HStack(spacing: 9) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Theme.textDim)
                    TextField(MovieLanguage.text("搜索标题、情绪或音效关键词", "Search title, mood, or sound"),
                              text: $query)
                        .textFieldStyle(.plain)
                        .onSubmit { if tab != .downloaded { searchOnline() } }
                        .accessibilityIdentifier("movieAudioLibrarySearch")
                }
                .padding(.horizontal, 10).frame(height: 31)
                .background(Theme.field, in: RoundedRectangle(cornerRadius: 7))
                if online == nil {
                    Picker(MovieLanguage.text("分类", "Category"), selection: $category) {
                        Text(MovieLanguage.text("全部分类", "All categories")).tag("")
                        ForEach(Set(candidates.map(\.category)).sorted(), id: \.self) { item in
                            Text(Self.categoryName(item)).tag(item)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 119)
                    .onChange(of: category) { selected.removeAll() }
                }
                if tab != .downloaded {
                    Button {
                        searchOnline()
                    } label: {
                        Label(MovieLanguage.text("在线搜索", "Search online"), systemImage: "globe")
                    }
                    .disabled(searchTask != nil)
                    .accessibilityIdentifier("movieAudioLibraryOnlineSearch")
                    if searchTask != nil { ProgressView().controlSize(.small) }
                }
            }
        }
    }

    private var results: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                if rows.isEmpty {
                    Text(tab == .downloaded && local.isEmpty
                         ? MovieLanguage.text("下载的音频将显示在这里。", "Downloaded audio appears here.")
                         : MovieLanguage.text("没有找到匹配的音频。", "No matching audio."))
                        .foregroundStyle(Theme.textDim).padding(26)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(rows) { asset in row(asset) }
            }
            .padding(.vertical, 9).padding(.horizontal, 14)
        }
        .background(Theme.bg)
    }

    private func row(_ asset: MovieAudioAsset) -> some View {
        let checked = selected.contains(asset.id)
        return HStack(spacing: 10) {
            Toggle(isOn: Binding(get: { checked }, set: { flag in
                if flag { selected.insert(asset.id) } else { selected.remove(asset.id) }
                focused = asset
            })) { Text(asset.displayTitle) }
            .toggleStyle(.checkbox).labelsHidden()
            .disabled(batchTask != nil)
            Button {
                focused = asset
                playback.toggle(asset, library: audio)
            } label: {
                if playback.loading == asset.id { ProgressView().controlSize(.small).frame(width: 25, height: 25) }
                else {
                    Image(systemName: playback.playing == asset.id ? "pause.fill" : "play.fill")
                        .font(.system(size: 10, weight: .semibold)).frame(width: 25, height: 25)
                }
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Theme.accent)
            .background(Theme.field, in: Circle())
            .accessibilityLabel(playback.playing == asset.id ? MovieLanguage.text("暂停试听", "Pause preview")
                                : MovieLanguage.text("试听", "Preview"))
            Button { focused = asset } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(asset.displayTitle).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                    Text(Self.categoryName(asset.category) + " · " + asset.source + " · " + asset.license)
                        .font(.system(size: 10.5)).foregroundStyle(Theme.textDim).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let time = asset.duration { Text(Self.time(time)).font(.system(size: 11)).monospacedDigit().foregroundStyle(Theme.textDim) }
            rowAction(asset)
        }
        .padding(.vertical, 6).padding(.horizontal, 8)
        .background(focused?.id == asset.id ? Theme.raised : Theme.panel, in: RoundedRectangle(cornerRadius: 7))
        .accessibilityIdentifier("movieAudioRow-" + asset.id)
    }

    @ViewBuilder private func rowAction(_ asset: MovieAudioAsset) -> some View {
        if downloading == asset.id {
            ProgressView().controlSize(.small).frame(width: 31)
        } else if downloaded.contains(asset.id) {
            Button { importSelected([asset]) } label: {
                Image(systemName: "plus").frame(width: 24)
            }
            .buttonStyle(.borderless)
            .disabled(isImporting || model.movieExecutionActive)
            .help(MovieLanguage.text("加入项目素材", "Add to project"))
            .accessibilityLabel(MovieLanguage.text("加入项目素材", "Add to project"))
        } else {
            Button { beginBatch([asset]) } label: {
                Image(systemName: rowErrors[asset.id] == nil ? "arrow.down.to.line" : "arrow.clockwise")
                    .frame(width: 24)
            }
            .buttonStyle(.borderless)
            .disabled(batchTask != nil)
            .help(rowErrors[asset.id] ?? MovieLanguage.text("下载到本机音频库", "Download to local audio library"))
            .accessibilityLabel(rowErrors[asset.id] == nil ? MovieLanguage.text("下载", "Download") : MovieLanguage.text("重试", "Retry"))
        }
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 11) {
            if let asset = focused {
                Text(asset.displayTitle).font(.system(size: 17, weight: .semibold)).textSelection(.enabled)
                Text(asset.author).font(.system(size: 12)).foregroundStyle(Theme.textDim).textSelection(.enabled)
                Divider()
                Link(asset.source, destination: asset.sourceURL).font(.system(size: 12))
                Link(asset.license, destination: asset.licenseURL).font(.system(size: 12))
                if asset.license.hasPrefix("CC-BY") {
                    Text(MovieLanguage.text("使用时请注明作者、来源和许可。", "Credit the creator, source, and license when using this audio."))
                        .font(.system(size: 11)).foregroundStyle(Theme.textDim)
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(asset.creditText, forType: .string)
                    message = MovieLanguage.text("已复制署名信息", "Attribution copied")
                } label: { Label(MovieLanguage.text("复制署名", "Copy credit"), systemImage: "doc.on.doc") }
                .accessibilityIdentifier("movieAudioCopyCredit")
                if let error = rowErrors[asset.id] {
                    Text(error).font(.system(size: 11)).foregroundStyle(Theme.accent)
                }
            } else {
                Text(MovieLanguage.text("选择音频查看作者与许可", "Select audio to see its creator and license"))
                    .font(.system(size: 12)).foregroundStyle(Theme.textDim)
            }
            Spacer()
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if batchTask != nil {
                ProgressView().controlSize(.small)
                Button(MovieLanguage.text("停止剩余下载", "Stop remaining downloads")) { batchTask?.cancel() }
            } else {
                Button {
                    selected = selectedRows.count == rows.count ? [] : Set(rows.map(\.id))
                } label: {
                    Text(selectedRows.count == rows.count && !rows.isEmpty ? MovieLanguage.text("取消全选", "Deselect all") :
                            MovieLanguage.text("选中当前结果", "Select shown"))
                }
                .disabled(rows.isEmpty)
            }
            if let status = playback.error ?? message {
                Text(status).font(.system(size: 11.5)).foregroundStyle(Theme.textDim).lineLimit(2)
                    .accessibilityIdentifier("movieAudioLibraryStatus")
            }
            Spacer(minLength: 4)
            if !selectedRows.isEmpty {
                Text(MovieLanguage.text("已选 \(selectedRows.count) 项", "\(selectedRows.count) selected"))
                    .font(.system(size: 11)).foregroundStyle(Theme.textDim)
            }
            Button(MovieLanguage.text("下载所选", "Download selected")) {
                beginBatch(selectedRows)
            }
            .disabled(batchTask != nil || selectedRows.allSatisfy { downloaded.contains($0.id) })
            .accessibilityIdentifier("movieAudioBatchDownload")
            Button(MovieLanguage.text("加入项目", "Add to project")) {
                importSelected(selectedRows)
            }
            .buttonStyle(.borderedProminent).tint(Theme.accent)
            .disabled(isImporting || model.movieExecutionActive || !selectedRows.contains(where: { downloaded.contains($0.id) }))
            .accessibilityIdentifier("movieAudioBatchImport")
        }
    }

    private func searchOnline() {
        guard let kind = tab.kind, searchTask == nil else { return }
        let words = query
        message = nil
        searchTask = Task {
            do {
                let found = try await audio.search(words, kind: kind, source: .commons, limit: 40)
                try Task.checkCancellation()
                online = found
                category = ""
                focused = nil
                selected.removeAll()
                if found.isEmpty { message = MovieLanguage.text("没有匹配的开放授权音频，可以换个词。", "No openly licensed audio matched. Try a different term.") }
                searchTask = nil
            } catch {
                guard !Task.isCancelled else { return }
                message = error.localizedDescription
                searchTask = nil
            }
        }
    }

    private func beginBatch(_ items: [MovieAudioAsset]) {
        let pending = items.filter { !downloaded.contains($0.id) }
        guard batchTask == nil, !pending.isEmpty else { return }
        message = nil
        batchTask = Task {
            var done = 0
            var failed = 0
            for asset in pending {
                if Task.isCancelled { break }
                downloading = asset.id
                rowErrors[asset.id] = nil
                do {
                    _ = try await audio.download(asset)
                    done += 1
                } catch {
                    rowErrors[asset.id] = error.localizedDescription
                    failed += 1
                }
                local = await audio.library()
                message = MovieLanguage.text("已下载 \(done)/\(pending.count) 项，失败 \(failed) 项",
                                             "Downloaded \(done)/\(pending.count), \(failed) failed")
            }
            downloading = nil
            batchTask = nil
        }
    }

    private func importSelected(_ assets: [MovieAudioAsset]) {
        guard !isImporting, !model.movieExecutionActive, !assets.isEmpty else { return }
        let document = model.agentDocumentID
        isImporting = true
        Task {
            var files: [URL] = []
            for asset in assets {
                if let file = await audio.localURL(asset.id) { files.append(file) }
            }
            guard Workspace.shared.active === model, model.agentDocumentID == document, !model.movieExecutionActive else {
                isImporting = false
                message = MovieLanguage.text("项目已切换或正在执行，请重试。", "The project changed or is executing. Try again.")
                return
            }
            guard !files.isEmpty else {
                isImporting = false
                message = MovieLanguage.text("请先下载音频。", "Download the audio first.")
                return
            }
            model.importFiles(files, offerMatch: false) { imported in
                isImporting = false
                message = MovieLanguage.text("已加入 \(imported.count) 项项目素材", "Added \(imported.count) audio assets to the project")
            }
        }
    }

    private static func time(_ seconds: Double) -> String {
        if seconds < 10 { return String(format: "%.1fs", seconds) }
        let rounded = Int(seconds.rounded())
        return String(format: "%d:%02d", rounded / 60, rounded % 60)
    }

    private static func categoryName(_ key: String) -> String {
        let terms: [String: (String, String)] = [
            "suspense": ("悬疑", "Suspense"), "action": ("动作", "Action"), "sad": ("悲伤", "Sad"),
            "romance": ("温情", "Romance"), "comedy": ("轻喜剧", "Comedy"), "ambient": ("氛围", "Ambient"),
            "uplifting": ("振奋", "Uplifting"), "transition": ("转场", "Transition"), "impact": ("冲击", "Impact"),
            "foley": ("拟音", "Foley"), "interface": ("界面", "Interface"), "sting": ("提示音", "Stings"),
            "commons": ("公共素材", "Commons"), "ambience": ("环境音", "Ambience")
        ]
        guard let (zh, en) = terms[key] else { return key }
        return MovieLanguage.text(zh, en)
    }
}

@MainActor
private final class MovieAudioPreviewPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playing: String?
    @Published private(set) var loading: String?
    @Published private(set) var error: String?
    private var task: Task<Void, Never>?
    private var player: AVAudioPlayer?
    private var scratch: URL?

    func toggle(_ asset: MovieAudioAsset, library: MovieAudioLibrary) {
        let repeatClick = playing == asset.id || loading == asset.id
        stop()
        if repeatClick { return }
        loading = asset.id
        task = Task {
            do {
                let preview = try await library.preview(asset)
                if Task.isCancelled {
                    if let scratch = preview.temporaryDirectory { try? FileManager.default.removeItem(at: scratch) }
                    return
                }
                scratch = preview.temporaryDirectory
                let output = try AVAudioPlayer(contentsOf: preview.file)
                output.delegate = self
                output.prepareToPlay()
                guard output.play() else { throw MovieAudioLibrary.Failure.decode }
                player = output
                playing = asset.id
                loading = nil
            } catch {
                guard !Task.isCancelled else { return }
                stop()
                self.error = error.localizedDescription
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        player?.stop()
        player = nil
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
        scratch = nil
        playing = nil
        loading = nil
        error = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finished = ObjectIdentifier(player)
        Task { @MainActor in
            if self.player.map(ObjectIdentifier.init) == finished { stop() }
        }
    }
}
