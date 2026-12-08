import Foundation

struct MovieAgentError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ACPRequestError: LocalizedError {
    let code: Int?
    let message: String
    var errorDescription: String? { message }

    func rejectsResume(of session: String) -> Bool {
        guard code == -32602 else { return false }
        return message.hasSuffix("session is not resumable: \(session)")
            || message.contains("session cwd does not match: ")
    }
}

@MainActor
final class ACPConnection {
    private struct Request {
        let continuation: CheckedContinuation<[String: Any], Error>
        let timer: Task<Void, Never>
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private var buffer = Data()
    private var nextID = 1
    private var requests: [Int: Request] = [:]
    private(set) var closed = false
    var onUpdate: (([String: Any]) -> Void)?
    var onPermission: ((Any, [String: Any]) -> Void)?

    init(runtime: URL, home: URL, cwd: URL, apiKey: String?) throws {
        let node = runtime.appendingPathComponent("bin/node")
        let cli = runtime.appendingPathComponent("node_modules/@deepseek-ai/dsh/lib/bin.js")
        let patch = MovieAgentRuntime.profileURL("movie.patch.yml", runtime: runtime)
        let files = FileManager.default
        guard files.isExecutableFile(atPath: node.path), files.fileExists(atPath: cli.path),
              files.fileExists(atPath: patch.path) else {
            throw MovieAgentError("此构建缺少官方 DSH 运行时。请使用带 Agent 的 AIYOUMOVIE 构建。")
        }
        try files.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.createDirectory(at: cwd, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        process.executableURL = node
        process.arguments = [cli.path, "--profile", "acp", "--patch", patch.path]
        process.currentDirectoryURL = cwd
        var env = ProcessInfo.processInfo.environment
        env["DSH_HOME"] = home.path
        env["HOME"] = home.path
        env["DSH_PERMISSION_MODE"] = "read-only"
        env["NO_COLOR"] = "1"
        env["DSH_TELEMETRY_DISABLED"] = "1"
        env["DEEPSEEK_API_KEY"] = apiKey
        process.environment = env
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        // Drain diagnostics without presenting raw runtime output, which can contain provider details.
        errors.fileHandleForReading.readabilityHandler = { _ = $0.availableData }
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            DispatchQueue.main.async { self?.receive(data) }
        }
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                self?.finish(MovieAgentError("DSH Agent 已退出。可从抽屉重新发送指令。"))
            }
        }
        do { try process.run() } catch {
            finish(error)
            throw error
        }
    }

    func request(_ method: String, _ params: [String: Any], seconds: Double = 30) async throws -> [String: Any] {
        let id = nextID
        nextID += 1
        return try await withCheckedThrowingContinuation { continuation in
            let timer = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                self?.finish(MovieAgentError("DSH 等待超时（\(method)）。请查看已完成的剪辑步骤后再试。"))
            }
            requests[id] = Request(continuation: continuation, timer: timer)
            do {
                try write(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            } catch {
                resolve(id, .failure(error))
            }
        }
    }

    func notify(_ method: String, _ params: [String: Any]) {
        try? write(["jsonrpc": "2.0", "method": method, "params": params])
    }

    func permission(_ id: Any, option: String?) {
        let outcome = option.map { ["outcome": "selected", "optionId": $0] } ?? ["outcome": "cancelled"]
        try? write(["jsonrpc": "2.0", "id": id, "result": ["outcome": outcome]])
    }

    func close() { finish(CancellationError()) }

    private func write(_ message: [String: Any]) throws {
        guard !closed else { throw MovieAgentError("DSH Agent 连接已关闭。") }
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(0x0a)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    private func receive(_ data: Data) {
        guard !closed else { return }
        if data.isEmpty {
            finish(MovieAgentError("DSH Agent 的消息流已关闭。"))
            return
        }
        buffer.append(data)
        while let end = buffer.firstIndex(of: 0x0a) {
            let line = Data(buffer[..<end])
            buffer.removeSubrange(...end)
            guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
            if let method = message["method"] as? String {
                let params = message["params"] as? [String: Any] ?? [:]
                switch method {
                case "session/update": onUpdate?(params)
                case "session/request_permission":
                    guard let id = message["id"] else { continue }
                    if let onPermission { onPermission(id, params) } else { permission(id, option: nil) }
                default:
                    if let id = message["id"] {
                        try? write(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Unsupported client method"]])
                    }
                }
            } else if let id = message["id"] as? Int {
                if let error = message["error"] as? [String: Any] {
                    let detail = error["message"] as? String ?? "DSH 返回协议错误。"
                    resolve(id, .failure(ACPRequestError(code: error["code"] as? Int, message: detail)))
                } else {
                    resolve(id, .success(message["result"] as? [String: Any] ?? [:]))
                }
            }
        }
        if buffer.count > 16 * 1024 * 1024 {
            finish(MovieAgentError("DSH 响应超过单条消息限制。"))
        }
    }

    private func resolve(_ id: Int, _ result: Result<[String: Any], Error>) {
        guard let request = requests.removeValue(forKey: id) else { return }
        request.timer.cancel()
        request.continuation.resume(with: result)
    }

    private func finish(_ error: Error) {
        guard !closed else { return }
        closed = true
        output.fileHandleForReading.readabilityHandler = nil
        errors.fileHandleForReading.readabilityHandler = nil
        try? input.fileHandleForWriting.close()
        let child = process
        if child.isRunning {
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if child.isRunning { child.terminate() }
            }
        }
        for id in Array(requests.keys) { resolve(id, .failure(error)) }
    }
}
