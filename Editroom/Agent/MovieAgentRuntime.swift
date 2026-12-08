import Combine
import CFNetwork
import CryptoKit
import Darwin
import Foundation

struct MovieCloudSkillUpdateResult: Decodable, Sendable {
    let installed: Int
    let present: Int
    let unavailable: Int
    let skillsRelease: Int
}

@MainActor
final class MovieAgentRuntime: ObservableObject {
    enum State: Equatable {
        case missing, downloading, installing, ready, failed(String)
    }

    enum CloudSkillsState {
        case idle, updating, cancelling, cancelled, finished(MovieCloudSkillUpdateResult), failed
    }

    static let shared = MovieAgentRuntime()

    @Published private(set) var state: State = .missing
    @Published private(set) var cloudSkillsState: CloudSkillsState = .idle

    private let components: URL
    private var installation: Task<Void, Never>?
    private var cloudSkillsUpdate: Task<Void, Never>?
    private var checkedStaging = false

    private init() {
        components = MovieAgent.support.appendingPathComponent("Components", isDirectory: true)
        state = runtimeURL == nil ? .missing : .ready
    }

    var isInstalling: Bool { installation != nil }
    var isUpdatingCloudSkills: Bool { cloudSkillsUpdate != nil }
    var hasBackgroundWork: Bool { isInstalling || isUpdatingCloudSkills }
    var hasInstalledComponent: Bool {
        FileManager.default.fileExists(atPath: components.appendingPathComponent(MovieAgentInstaller.componentName).path)
    }

    var runtimeURL: URL? {
        guard installation == nil else { return nil }
        let installed = components.appendingPathComponent(MovieAgentInstaller.componentName, isDirectory: true)
        if MovieAgentInstaller.isReady(installed) { return installed }
        // An explicitly prepared development build may still contain DSH.
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("AgentRuntime", isDirectory: true),
           MovieAgentInstaller.hasRuntimeFiles(bundled) { return bundled }
        return nil
    }

    func refresh() {
        guard installation == nil else { return }
        if !checkedStaging {
            checkedStaging = true
            let components = self.components
            Task.detached { MovieAgentInstaller.removeAbandonedStages(in: components) }
        }
        if runtimeURL != nil {
            state = .ready
        } else if state == .ready {
            state = .missing
        }
    }

    nonisolated static func profileURL(_ filename: String, runtime: URL) -> URL {
        if let setup = Bundle.main.resourceURL?.appendingPathComponent("AgentSetup", isDirectory: true) {
            let bundled = setup.appendingPathComponent(filename)
            if FileManager.default.fileExists(atPath: bundled.path) { return bundled }
        }
        return runtime.appendingPathComponent(filename)
    }

    nonisolated static func validate(runtime: URL) async throws {
        guard let setup = Bundle.main.resourceURL?.appendingPathComponent("AgentSetup", isDirectory: true) else { return }
        try await MovieAgentInstaller.validate(runtime: runtime, setup: setup)
    }

    nonisolated static func prepareDefaultEditingSkills(runtime: URL, cache: URL, agentsHome: URL) async -> Bool {
        guard let helper = Bundle.main.url(forResource: "InstallDefaultEditingSkills", withExtension: "cjs") else { return true }
        return (try? await MovieAgentInstaller.prepareDefaultEditingSkills(runtime: runtime, helper: helper,
                                                                           cache: cache, agentsHome: agentsHome)) ?? false
    }

    func startCloudSkillsUpdate() {
        guard MovieActivation.shared.permits(.agent), cloudSkillsUpdate == nil, runtimeURL != nil else { return }
        cloudSkillsState = .updating
        cloudSkillsUpdate = Task {
            let result: CloudSkillsState
            do {
                let report = try await updateCloudEditingSkills()
                try Task.checkCancellation()
                result = .finished(report)
            } catch is CancellationError {
                result = .cancelled
            } catch {
                result = .failed
            }
            cloudSkillsUpdate = nil
            cloudSkillsState = result
        }
    }

    func cancelCloudSkillsUpdate() {
        guard let cloudSkillsUpdate else { return }
        cloudSkillsState = .cancelling
        cloudSkillsUpdate.cancel()
    }

    private func updateCloudEditingSkills() async throws -> MovieCloudSkillUpdateResult {
        try MovieActivation.shared.require(.agent)
        guard let runtime = runtimeURL,
              let helper = Bundle.main.url(forResource: "InstallDefaultEditingSkills", withExtension: "cjs") else {
            throw MovieAgentInstaller.Failure.setup
        }
        let cache = components.appendingPathComponent("EditingSkills", isDirectory: true)
        let workbenches = MovieAgent.support.appendingPathComponent("Workbench", isDirectory: true)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let directories = (try? FileManager.default.contentsOfDirectory(
            at: workbenches, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
        )) ?? []
        let homes = directories.compactMap { directory -> URL? in
            guard UUID(uuidString: directory.lastPathComponent) != nil,
                  let properties = try? directory.resourceValues(forKeys: keys),
                  properties.isDirectory == true, properties.isSymbolicLink != true else { return nil }
            return directory.appendingPathComponent(".agents", isDirectory: true)
        }
        return try await MovieAgentInstaller.updateCloudEditingSkills(runtime: runtime, helper: helper, cache: cache, homes: homes)
    }

    func cancelInstallation() {
        installation?.cancel()
    }

    func cancelBackgroundWorkAndWait() async {
        let installed = installation
        let skills = cloudSkillsUpdate
        cancelInstallation()
        cancelCloudSkillsUpdate()
        await installed?.value
        await skills?.value
    }

    func install(repair: Bool = false) {
        guard MovieActivation.shared.permits(.agent) else { return }
        guard installation == nil else { return }
        if !repair && runtimeURL != nil {
            state = .ready
            return
        }
        guard let setup = Bundle.main.resourceURL?.appendingPathComponent("AgentSetup", isDirectory: true) else {
            state = .failed(MovieAgentInstaller.Failure.setup.localizedDescription)
            return
        }

        state = .downloading
        let components = self.components
        installation = Task {
            let result: State
            do {
                try await MovieAgentInstaller.install(from: setup, to: components, repair: repair) {
                    await MainActor.run { self.state = .installing }
                }
                result = .ready
            } catch is CancellationError {
                result = repair ? .failed(MovieLanguage.text("已取消 DSH 修复。", "DSH repair was cancelled.")) : .missing
            } catch {
                result = .failed(error.localizedDescription)
            }
            installation = nil
            state = result
        }
    }
}

private enum MovieAgentInstaller {
    static let componentName = "DSH-0.2.3-alpha.3-r1"
    private static let nodeName = "node-v26.13.1-darwin-arm64"
    private static let nodeURL = URL(string: "https://nodejs.org/dist/v26.13.1/\(nodeName).tar.gz")!
    private static let nodeSHA256 = "aec2514ea1ceb2ba52455e9ec65986f6749a06dd759e5db2a72e6889668c9735"

    enum Failure: LocalizedError {
        case setup, download, verification, runtime, unhealthy

        var errorDescription: String? {
            switch self {
            case .setup:
                MovieLanguage.text("缺少 DSH 安装文件。", "The DSH setup files are missing.")
            case .download:
                MovieLanguage.text("未能从 Node.js 下载组件，请检查网络连接。", "Could not download the component from Node.js. Check your network connection.")
            case .verification:
                MovieLanguage.text("Node.js 下载文件校验失败。", "The Node.js download failed verification.")
            case .runtime:
                MovieLanguage.text("安装 DSH 依赖失败。请检查能否连接 npm 软件仓库以及可用磁盘空间。", "Could not install the DSH dependencies. Check your npm registry connection and available disk space.")
            case .unhealthy:
                MovieLanguage.text("已安装的 DSH 组件不完整，请修复后重试。", "The installed DSH component is incomplete. Repair it and try again.")
            }
        }
    }

    static func hasRuntimeFiles(_ runtime: URL) -> Bool {
        let files = FileManager.default
        return files.isExecutableFile(atPath: runtime.appendingPathComponent("bin/node").path)
            && ["node_modules/.package-lock.json", "node_modules/@deepseek-ai/dsh/lib/bin.js",
                "node_modules/openai/package.json", "node_modules/@anthropic-ai/sdk/package.json"].allSatisfy {
                files.fileExists(atPath: runtime.appendingPathComponent($0).path)
            }
    }

    static func isReady(_ runtime: URL) -> Bool {
        hasRuntimeFiles(runtime) && FileManager.default.fileExists(atPath: runtime.appendingPathComponent(".complete").path)
    }

    static func validate(runtime: URL, setup: URL) async throws {
        do {
            try await run(runtime.appendingPathComponent("bin/node"),
                          [setup.appendingPathComponent("install-dsh.cjs").path, "--check", runtime.path],
                          in: runtime, timeout: .seconds(20))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.unhealthy
        }
    }

    static func prepareDefaultEditingSkills(runtime: URL, helper: URL, cache: URL, agentsHome: URL) async throws -> Bool {
        struct Report: Decodable { let unavailable: Int }
        let data = try await skillInstaller(runtime: runtime, helper: helper, arguments: [cache.path, agentsHome.path],
                                            timeout: .seconds(8))
        return try JSONDecoder().decode(Report.self, from: data).unavailable == 0
    }

    static func updateCloudEditingSkills(runtime: URL, helper: URL, cache: URL, homes: [URL]) async throws -> MovieCloudSkillUpdateResult {
        do {
            let data = try await skillInstaller(runtime: runtime, helper: helper, arguments: ["--update-cloud", cache.path] + homes.map(\.path),
                                                timeout: .seconds(100), cooperativeCancellation: true)
            return try JSONDecoder().decode(MovieCloudSkillUpdateResult.self, from: data)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MovieAgentError(MovieLanguage.text("云端 Skills 下载或验签失败，请稍后重试。",
                                                      "Could not download or verify the cloud Skills. Try again shortly."))
        }
    }

    private static func skillInstaller(runtime: URL, helper: URL, arguments: [String], timeout: Duration,
                                       cooperativeCancellation: Bool = false) async throws -> Data {
        let proxies = Set(["HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy"])
        var environment = ProcessInfo.processInfo.environment.filter { proxies.contains($0.key) }
        environment["NODE_USE_ENV_PROXY"] = "1"
        let report = Pipe()
        try await run(runtime.appendingPathComponent("bin/node"), [helper.path] + arguments,
                      in: runtime, extraEnvironment: environment, timeout: timeout, output: report,
                      cooperativeCancellation: cooperativeCancellation)
        try? report.fileHandleForWriting.close()
        return report.fileHandleForReading.readDataToEndOfFile()
    }

    static func install(from setup: URL, to components: URL, repair: Bool,
                        installing: @Sendable () async -> Void) async throws {
        let files = FileManager.default
        let script = setup.appendingPathComponent("install-dsh.cjs")
        guard files.fileExists(atPath: script.path) else { throw Failure.setup }

        try files.createDirectory(at: components, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let parent = components.resolvingSymlinksInPath()
        let destination = parent.appendingPathComponent(componentName, isDirectory: true)
        if !repair && isReady(destination) { return }
        removeAbandonedStages(in: parent)
        let cache = parent.appendingPathComponent(".dsh-cache", isDirectory: true)
        try files.createDirectory(at: cache, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let archive = try await nodeArchive(in: cache)
        await installing()

        let staging = parent.appendingPathComponent(".dsh-install-\(getpid())-\(UUID())", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        let runtime = staging.appendingPathComponent("runtime", isDirectory: true)
        let bin = runtime.appendingPathComponent("bin", isDirectory: true)
        let official = staging.appendingPathComponent(nodeName, isDirectory: true)
        try await run(URL(fileURLWithPath: "/usr/bin/tar"), ["-xzf", archive.path, "-C", staging.path], in: staging)
        try files.createDirectory(at: bin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let node = bin.appendingPathComponent("node")
        try files.copyItem(at: official.appendingPathComponent("bin/node"), to: node)
        try files.copyItem(at: official.appendingPathComponent("LICENSE"), to: runtime.appendingPathComponent("Node-LICENSE"))
        let npm = official.appendingPathComponent("lib/node_modules/npm/bin/npm-cli.js")
        let proxies = await MovieAgentRegistryProxy.environment()
        try await run(node, [script.path, npm.path, runtime.path, cache.appendingPathComponent("npm").path],
                      in: staging, extraEnvironment: proxies)
        try Task.checkCancellation()
        guard hasRuntimeFiles(runtime) else { throw Failure.runtime }
        try Data().write(to: runtime.appendingPathComponent(".complete"))
        if !repair && isReady(destination) { return }
        if files.fileExists(atPath: destination.path) {
            _ = try files.replaceItemAt(destination, withItemAt: runtime)
        } else {
            do { try files.moveItem(at: runtime, to: destination) }
            catch { if !isReady(destination) { throw error } }
        }
        guard isReady(destination) else { throw Failure.runtime }
    }

    private static func nodeArchive(in cache: URL) async throws -> URL {
        let files = FileManager.default
        let archive = cache.appendingPathComponent(nodeName + ".tar.gz")
        if (try? isVerified(archive)) == true { return archive }
        try Task.checkCancellation()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 600
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (downloaded, response): (URL, URLResponse)
        do { (downloaded, response) = try await session.download(from: nodeURL) }
        catch {
            try Task.checkCancellation()
            throw Failure.download
        }
        defer { try? files.removeItem(at: downloaded) }
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else { throw Failure.download }
        guard try isVerified(downloaded) else { throw Failure.verification }
        try Task.checkCancellation()
        let temporary = cache.appendingPathComponent(".archive-\(UUID())")
        defer { try? files.removeItem(at: temporary) }
        try files.moveItem(at: downloaded, to: temporary)
        guard rename(temporary.path, archive.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return archive
    }

    static func removeAbandonedStages(in directory: URL) {
        let files = FileManager.default
        let prefix = ".dsh-install-"
        let entries = (try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for entry in entries where entry.lastPathComponent.hasPrefix(prefix) {
            let suffix = entry.lastPathComponent.dropFirst(prefix.count)
            let parts = suffix.split(separator: "-", maxSplits: 1)
            if parts.count == 2, let pid = pid_t(parts[0]), pid > 0, UUID(uuidString: String(parts[1])) != nil {
                guard kill(pid, 0) == -1, errno == ESRCH else { continue }
            } else if UUID(uuidString: String(suffix)) != nil {
                // Older versions did not record ownership. Allow a concurrent older installer to finish.
                guard let date = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      Date().timeIntervalSince(date) > 86400 else { continue }
            } else {
                continue
            }
            try? files.removeItem(at: entry)
        }
    }

    private static func isVerified(_ url: URL) throws -> Bool {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var sha = SHA256()
        while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            sha.update(data: data)
        }
        return sha.finalize().map { String(format: "%02x", $0) }.joined() == nodeSHA256
    }

    private static func run(_ tool: URL, _ arguments: [String], in directory: URL,
                            extraEnvironment: [String: String] = [:], timeout: Duration? = nil,
                            output: Pipe? = nil, cooperativeCancellation: Bool = false) async throws {
        let child = Process()
        child.executableURL = tool
        child.arguments = arguments
        child.currentDirectoryURL = directory
        child.environment = ["PATH": "/usr/bin:/bin", "HOME": directory.path, "TMPDIR": directory.path]
            .merging(extraEnvironment, uniquingKeysWith: { _, proxy in proxy })
        let input = cooperativeCancellation ? Pipe() : nil
        let cancelInput = input?.fileHandleForWriting
        let allowsCancelLine = cancelInput.map { fcntl($0.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 } ?? false
        if let input, allowsCancelLine { child.standardInput = input }
        else { child.standardInput = FileHandle.nullDevice }
        if let output { child.standardOutput = output }
        else { child.standardOutput = FileHandle.nullDevice }
        child.standardError = FileHandle.nullDevice
        let launch = MovieAgentProcess(child, cancelInput: allowsCancelLine ? cancelInput : nil)
        let watchdog = timeout.map { timeout in
            Task {
                do { try await Task.sleep(for: timeout) }
                catch { return }
                launch.cancel()
            }
        }
        defer { watchdog?.cancel() }
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                child.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                do { try launch.start() }
                catch {
                    child.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: { launch.cancel() }
        try Task.checkCancellation()
        guard result == 0 else { throw Failure.runtime }
    }
}

private final class MovieAgentProcess: @unchecked Sendable {
    private let lock = NSLock()
    private let child: Process
    private let cancelInput: FileHandle?
    private var cancelled = false

    init(_ child: Process, cancelInput: FileHandle?) {
        self.child = child
        self.cancelInput = cancelInput
    }

    func start() throws {
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            try child.run()
        }
    }

    func cancel() {
        lock.withLock {
            guard !cancelled else { return }
            cancelled = true
            guard child.isRunning else { return }
            if let cancelInput {
                do {
                    try cancelInput.write(contentsOf: Data("cancel\n".utf8))
                    try? cancelInput.close()
                    return
                } catch {
                    // The helper may have closed stdin while finishing.
                }
            }
            child.terminate()
        }
    }
}

private enum MovieAgentRegistryProxy {
    private static let registry = URL(string: "https://registry.npmjs.org/")!

    static func environment() async -> [String: String] {
        let keys = Set(["HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy"])
        var result = ProcessInfo.processInfo.environment.filter { keys.contains($0.key) && !$0.value.isEmpty }
        if result["HTTPS_PROXY"] == nil, result["https_proxy"] == nil {
            result["HTTPS_PROXY"] = await withCheckedContinuation { continuation in
                // CFNetwork evaluates PAC on a run loop. Keep its I/O off the editor's executor.
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: systemProxy())
                }
            }
        }
        return result
    }

    private static func systemProxy() -> String? {
        guard let configuration = CFNetworkCopySystemProxySettings()?.takeRetainedValue() else { return nil }
        let choices = CFNetworkCopyProxiesForURL(registry as CFURL, configuration).takeRetainedValue()
        return select(choices as? [[String: Any]] ?? [], resolvePAC: true)
    }

    private static func select(_ choices: [[String: Any]], resolvePAC: Bool) -> String? {
        let direct = kCFProxyTypeNone as String
        let pacURL = kCFProxyTypeAutoConfigurationURL as String
        let pacScript = kCFProxyTypeAutoConfigurationJavaScript as String
        for choice in choices {
            guard let type = choice[kCFProxyTypeKey as String] as? String else { continue }
            switch type {
            case direct:
                return nil
            case pacURL where resolvePAC:
                guard let url = choice[kCFProxyAutoConfigurationURLKey as String] as? URL,
                      let evaluated = evaluatePAC(url: url) else { continue }
                return select(evaluated, resolvePAC: false)
            case pacScript where resolvePAC:
                guard let script = choice[kCFProxyAutoConfigurationJavaScriptKey as String] as? String,
                      let evaluated = evaluatePAC(script: script) else { continue }
                return select(evaluated, resolvePAC: false)
            default:
                let schemes = [kCFProxyTypeHTTP as String: "http", kCFProxyTypeHTTPS as String: "http",
                               kCFProxyTypeSOCKS as String: "socks5"]
                guard let scheme = schemes[type], let host = choice[kCFProxyHostNameKey as String] as? String,
                      let port = choice[kCFProxyPortNumberKey as String] as? Int, (1...65535).contains(port) else { continue }
                var url = URLComponents()
                url.scheme = scheme
                url.host = host
                url.port = port
                if let value = url.url?.absoluteString { return value }
            }
        }
        return nil
    }

    private final class PACResult {
        var finished = false
        var choices: [[String: Any]]?
    }

    private static func evaluatePAC(url: URL? = nil, script: String? = nil) -> [[String: Any]]? {
        let result = PACResult()
        var context = CFStreamClientContext(version: 0, info: Unmanaged.passUnretained(result).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let complete: CFProxyAutoConfigurationResultCallback = { info, proxies, error in
            let result = Unmanaged<PACResult>.fromOpaque(info).takeUnretainedValue()
            result.choices = error == nil ? proxies as? [[String: Any]] : nil
            result.finished = true
        }
        let source: CFRunLoopSource
        if let url {
            source = CFNetworkExecuteProxyAutoConfigurationURL(url as CFURL, registry as CFURL, complete, &context)
        } else if let script {
            source = CFNetworkExecuteProxyAutoConfigurationScript(script as CFString, registry as CFURL, complete, &context)
        } else {
            return nil
        }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .defaultMode)
        defer { CFRunLoopSourceInvalidate(source) }
        let deadline = Date().addingTimeInterval(8)
        while !result.finished, Date() < deadline {
            CFRunLoopRunInMode(.defaultMode, 0.2, true)
        }
        return result.choices
    }
}
