import AppKit
import Darwin
import Sparkle
import UniformTypeIdentifiers

let codexInstallCommand = "brew install --cask codex"
let workBuddyInstallURL = "https://copilot.tencent.com/cli"

struct Window: Decodable {
    let usedPercent: Double
    let windowDurationMins: Int?
    let resetsAt: Double?
    var remaining: Int { Int(max(0, min(100, 100 - usedPercent)).rounded(.down)) }
    var label: String {
        guard let minutes = windowDurationMins, minutes > 0 else { return "额度" }
        if minutes % 1440 == 0 { return "\(minutes / 1440)天" }
        if minutes % 60 == 0 { return "\(minutes / 60)小时" }
        return "\(minutes)分钟"
    }
    var shortLabel: String {
        guard let minutes = windowDurationMins, minutes > 0 else { return "余" }
        if minutes % 10080 == 0 { return "\(minutes / 10080)w" }
        if minutes % 1440 == 0 { return "\(minutes / 1440)d" }
        if minutes % 60 == 0 { return "\(minutes / 60)h" }
        return "\(minutes)m"
    }
}

struct Bucket: Decodable {
    let limitName: String?
    let primary: Window?
    let secondary: Window?
    let planType: String?
    var windows: [Window] { [primary, secondary].compactMap { $0 } }
}

struct Quota: Decodable {
    let rateLimits: Bucket?
    let rateLimitsByLimitId: [String: Bucket]?
    var buckets: [(String, Bucket)] {
        if let all = rateLimitsByLimitId, !all.isEmpty {
            return all.keys.sorted { ($0 == "codex" ? "" : $0) < ($1 == "codex" ? "" : $1) }
                .map { ($0, all[$0]!) }
        }
        return rateLimits.map { [("codex", $0)] } ?? []
    }
    var title: String {
        guard let first = buckets.first, !first.1.windows.isEmpty else { return "额度暂无" }
        return first.1.windows.map { "\($0.shortLabel): \($0.remaining)%" }.joined(separator: " · ")
    }
    var statusBarTitle: String {
        let separator = buckets.first?.1.windows.count == 1 ? ": " : " · "
        return title.replacingOccurrences(of: separator, with: "\n")
    }
    func weeklyRange(now: Date = Date()) -> DateInterval? {
        guard let window = buckets.first?.1.windows.first(where: { $0.windowDurationMins == 10080 }),
              let reset = window.resetsAt, reset.isFinite else { return nil }
        let end = Date(timeIntervalSince1970: reset)
        let start = end.addingTimeInterval(-7 * 24 * 60 * 60)
        guard start <= now, now < end else { return nil }
        return DateInterval(start: start, end: end)
    }
}

enum QueryError: String, Error {
    case missingCLI = "未找到 Codex CLI，请安装后重试"
    case launch = "无法启动 Codex CLI"
    case handshake = "Codex 初始化失败，请检查 CLI 登录状态"
    case request = "无法读取额度，请确认 Codex 已使用 ChatGPT 账户登录"
    case response = "Codex 返回了无法识别的额度数据"
    case timeout = "读取超时，请检查网络后重试"
}

func executable(named name: String) -> String? {
    let paths = ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)"]
        + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/\(name)" }
    return paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
}

func codexExecutable() -> String? {
    let native = ["/opt/homebrew/bin/codex.opencodex-real", "/usr/local/bin/codex.opencodex-real"]
    return native.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) ?? executable(named: "codex")
}


func importWorkBuddyClaudeDesktop(port: Int, library: URL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Claude-3p/configLibrary")) throws {
    let files = FileManager.default
    let profileName = "WorkBuddy"
    // A stable ID lets a retry finish publishing the same new profile.
    let newProfileID = "f2bf5f20-978c-429a-9c72-b7a7845967c9"
    let metadataURL = library.appendingPathComponent("_meta.json")

    func readObject(_ url: URL, fallback: [String: Any] = [:]) throws -> [String: Any] {
        guard files.fileExists(atPath: url.path) else { return fallback }
        guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw WorkBuddyError.message("Claude Desktop 3P 配置格式无效：\(url.lastPathComponent)")
        }
        return object
    }

    var metadata = try readObject(metadataURL, fallback: ["entries": []])
    guard var entries = metadata["entries"] as? [[String: Any]] else {
        throw WorkBuddyError.message("Claude Desktop 3P 配置列表格式无效")
    }
    let existing = entries.first { $0["name"] as? String == profileName }
    let id: String
    if let existing {
        guard let value = existing["id"] as? String,
              value.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$"#, options: .regularExpression) != nil else {
            throw WorkBuddyError.message("Claude Desktop 3P 的 WorkBuddy 配置 ID 无效")
        }
        id = value
    } else {
        id = newProfileID
        entries.append(["id": id, "name": profileName])
    }

    let profileURL = library.appendingPathComponent(id + ".json")
    var profile = try readObject(profileURL)
    profile.merge([
        "inferenceProvider": "gateway", "inferenceCredentialKind": "static",
        "inferenceGatewayBaseUrl": "http://127.0.0.1:\(port)/workbuddy",
        "inferenceGatewayApiKey": workBuddyAPIKey, "inferenceGatewayAuthScheme": "x-api-key",
        "modelDiscoveryEnabled": false, "desktopHome": "standard",
        "inferenceModels": [["name": WorkBuddyMessages.desktopDeepSeekAlias, "labelOverride": "DeepSeek V4.1 Flash",
                             "supports1m": true, "prefer1m": true, "behavesAs": WorkBuddyMessages.desktopModelFamily,
                             "maxEffort": "max"]],
    ]) { _, imported in imported }

    try files.createDirectory(at: library, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try JSONSerialization.data(withJSONObject: profile, options: [.prettyPrinted, .sortedKeys]).write(to: profileURL, options: .atomic)
    try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: profileURL.path)
    if existing == nil || metadata["appliedId"] as? String != id {
        metadata["entries"] = entries
        metadata["appliedId"] = id
        try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys]).write(to: metadataURL, options: .atomic)
    }
}

// T3 Code 的 WorkBuddy provider 走 Pi driver：写 Pi 的 models.json，再登记一个 pi 实例。
let t3CodeAppPaths = ["/Applications/T3 Code (Beta).app", "/Applications/T3 Code.app"]
let t3PiRuntimePackage = "@earendil-works/pi-coding-agent"
var t3CodeInstalled: Bool {
    t3CodeAppPaths.contains { FileManager.default.fileExists(atPath: $0) }
}

func t3CodeStateURL(base: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3")) -> URL {
    base.appendingPathComponent("userdata/settings.json")
}

/// 把代理返回的 WorkBuddy 模型转成 Pi 的 models.json 条目。
/// 只保留对话模型，并按上游能力标注上下文和推理档位。
func piWorkBuddyModels(_ models: [WorkBuddyModel]) -> [[String: Any]] {
    models.filter { $0.type == "chat" }.map { model in
        var entry: [String: Any] = ["id": model.id, "name": model.name]
        if let context = model.maxInput, context > 0 { entry["contextWindow"] = context }
        if let output = model.maxOutput, output > 0 { entry["maxTokens"] = output }
        entry["reasoning"] = model.reasoning
        if model.images { entry["input"] = ["text", "image"] }
        if model.reasoning { entry["thinkingLevelMap"] = ["max": "max"] }
        return entry
    }
}

func piWorkBuddyProvider(models: [WorkBuddyModel]) -> [String: Any] {
    [
        "baseUrl": "http://127.0.0.1:\(WorkBuddyProxy.port)\(workBuddyAPIPrefix)",
        "api": "openai-completions", "apiKey": workBuddyAPIKey, "authHeader": true,
        "models": piWorkBuddyModels(models),
    ]
}

/// 合并写 models.json：只替换 workbuddy provider，保留其他 provider 和未知字段。
func writePiWorkBuddyModels(_ models: [WorkBuddyModel], directory: URL) throws {
    let files = FileManager.default
    let url = directory.appendingPathComponent("models.json")
    var root: [String: Any] = [:]
    if files.fileExists(atPath: url.path) {
        guard let existing = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw WorkBuddyError.message("Pi 的 models.json 格式无效：\(url.path)")
        }
        root = existing
    }
    var providers = root["providers"] as? [String: Any] ?? [:]
    providers["workbuddy"] = piWorkBuddyProvider(models: models)
    root["providers"] = providers
    try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
    try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
}

/// Pi 的入口脚本，优先用 T3 Code 已经指向的那个运行时。
func piBinaryCandidates() -> [String] {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let t3Pi = home + "/.pi/workbuddy-runtime/node_modules/.bin/pi"
    return [t3Pi, home + "/.pi/workbuddy-runtime/node_modules/" + t3PiRuntimePackage + "/dist/bundle/cli.js",
            "/opt/homebrew/bin/pi", "/usr/local/bin/pi"]
}

func installedPiBinary() -> String? {
    piBinaryCandidates().first { FileManager.default.isExecutableFile(atPath: $0) }
}

/// 确保本机有可用的 Pi：已有就直接用，否则把官方包装到 helper 自己的运行时目录。
func ensurePiBinary() throws -> String {
    if let existing = installedPiBinary() { return existing }
    guard let npm = executable(named: "npm") else {
        throw WorkBuddyError.message("未找到 npm，请先安装 Node.js：brew install node")
    }
    let runtime = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".pi/workbuddy-runtime")
    try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: npm)
    process.arguments = ["install", "--prefix", runtime.path, "--no-fund", "--no-audit", "\(t3PiRuntimePackage)@1"]
    var environment = ProcessInfo.processInfo.environment
    environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (environment["PATH"] ?? "")
    process.environment = environment
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0,
          FileManager.default.isExecutableFile(atPath: runtime.appendingPathComponent("node_modules/.bin/pi").path) else {
        throw WorkBuddyError.message("安装 Pi 运行时失败：" + String(decoding: data, as: UTF8.self).suffix(400))
    }
    return runtime.appendingPathComponent("node_modules/.bin/pi").path
}

/// 写入 T3 Code 的 pi provider 实例，保留其他设置与实例。
func importWorkBuddyT3Code(models: [WorkBuddyModel], piBinary: String, settings: URL = t3CodeStateURL(),
                           piDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".pi/agent")) throws {
    let files = FileManager.default
    try writePiWorkBuddyModels(models, directory: piDirectory)
    var root: [String: Any] = [:]
    if files.fileExists(atPath: settings.path) {
        guard let existing = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any] else {
            throw WorkBuddyError.message("T3 Code 的 settings.json 格式无效：\(settings.path)")
        }
        root = existing
    }
    var instances = root["providerInstances"] as? [String: Any] ?? [:]
    instances["workbuddy"] = [
        "driver": "pi", "displayName": "WorkBuddy", "enabled": true,
        "config": ["binaryPath": piBinary, "launchArgs": "--approve"],
    ]
    root["providerInstances"] = instances
    try files.createDirectory(at: settings.deletingLastPathComponent(),
                              withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]).write(to: settings, options: .atomic)
}

private func selfTestWorkBuddyT3CodeImport() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let settings = root.appendingPathComponent("userdata/settings.json")
    let pi = root.appendingPathComponent("pi")
    try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(#"{"providerInstances":{"cursor":{"driver":"cursor","enabled":true}},"defaultThreadEnvMode":"worktree"}"#.utf8)
        .write(to: settings)
    try FileManager.default.createDirectory(at: pi, withIntermediateDirectories: true)
    try Data(#"{"providers":{"other":{"baseUrl":"http://x/v1","api":"openai-completions"}}}"#.utf8)
        .write(to: pi.appendingPathComponent("models.json"))

    let models = [WorkBuddyModel(["id": "chat-a", "name": "Chat A", "maxInputTokens": 300_000,
                                  "maxOutputTokens": 48_000, "supportsReasoning": true,
                                  "supportsImages": true, "supportsToolCall": true])!,
                  WorkBuddyModel(["id": "plain-b", "name": "Plain B"])!,
                  WorkBuddyModel(["id": "img-c", "name": "Image", "tags": ["image"]])!]
    try importWorkBuddyT3Code(models: models, piBinary: "/bin/pi", settings: settings, piDirectory: pi)
    try importWorkBuddyT3Code(models: models, piBinary: "/bin/pi", settings: settings, piDirectory: pi)

    let t3 = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as! [String: Any]
    let instances = t3["providerInstances"] as! [String: Any]
    precondition(Set(instances.keys) == ["cursor", "workbuddy"])
    let buddy = instances["workbuddy"] as! [String: Any]
    precondition(buddy["driver"] as? String == "pi" && buddy["enabled"] as? Bool == true)
    let config = buddy["config"] as! [String: Any]
    precondition(config["binaryPath"] as? String == "/bin/pi" && config["launchArgs"] as? String == "--approve")
    precondition(t3["defaultThreadEnvMode"] as? String == "worktree")

    let modelsFile = try JSONSerialization.jsonObject(with: Data(contentsOf: pi.appendingPathComponent("models.json"))) as! [String: Any]
    let providers = modelsFile["providers"] as! [String: Any]
    precondition(Set(providers.keys) == ["other", "workbuddy"])
    let provider = providers["workbuddy"] as! [String: Any]
    precondition(provider["baseUrl"] as? String == "http://127.0.0.1:\(WorkBuddyProxy.port)/workbuddy/v1")
    precondition(provider["api"] as? String == "openai-completions" && provider["authHeader"] as? Bool == true)
    let entries = provider["models"] as! [[String: Any]]
    precondition(entries.map { $0["id"] as? String } == ["chat-a", "plain-b"], "Only chat models are importable")
    precondition(entries[0]["contextWindow"] as? Int == 300_000 && entries[0]["maxTokens"] as? Int == 48_000)
    precondition(entries[0]["reasoning"] as? Bool == true && entries[0]["input"] as? [String] == ["text", "image"])
    precondition(entries[0]["thinkingLevelMap"] as? [String: String] == ["max": "max"])
    precondition(entries[1]["reasoning"] as? Bool == false && entries[1]["input"] == nil)
    precondition(entries[1]["thinkingLevelMap"] == nil)
}

private func selfTestWorkBuddyClaudeDesktopImport() throws {
    let library = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: library) }
    try importWorkBuddyClaudeDesktop(port: 58100, library: library)
    let metadataURL = library.appendingPathComponent("_meta.json")
    var metadata = try JSONSerialization.jsonObject(with: Data(contentsOf: metadataURL)) as! [String: Any]
    let workBuddyID = metadata["appliedId"] as! String
    let profileURL = library.appendingPathComponent(workBuddyID + ".json")
    var profile = try JSONSerialization.jsonObject(with: Data(contentsOf: profileURL)) as! [String: Any]
    profile["defaultModelEffort"] = "high"
    try JSONSerialization.data(withJSONObject: profile).write(to: profileURL)

    var entries = metadata["entries"] as! [[String: Any]]
    entries.append(["id": "other", "name": "Other Gateway"])
    metadata["entries"] = entries
    metadata["appliedId"] = "other"
    try JSONSerialization.data(withJSONObject: metadata).write(to: metadataURL)
    let otherURL = library.appendingPathComponent("other.json")
    let otherProfile = Data(#"{"inferenceProvider":"gateway"}"#.utf8)
    try otherProfile.write(to: otherURL)

    try importWorkBuddyClaudeDesktop(port: 58101, library: library)
    try importWorkBuddyClaudeDesktop(port: 58101, library: library)
    let selected = try JSONSerialization.jsonObject(with: Data(contentsOf: metadataURL)) as! [String: Any]
    precondition(selected["appliedId"] as? String == workBuddyID)
    precondition(NSArray(array: selected["entries"] as! [Any]).isEqual(to: entries))
    let preserved = try Data(contentsOf: otherURL)
    precondition(preserved == otherProfile)
    let updated = try JSONSerialization.jsonObject(with: Data(contentsOf: profileURL)) as! [String: Any]
    let models = updated["inferenceModels"] as! [[String: Any]]
    precondition(models.count == 1 && models[0]["name"] as? String == WorkBuddyMessages.desktopDeepSeekAlias)
    precondition(models[0]["maxEffort"] as? String == "max" && models[0]["behavesAs"] as? String == WorkBuddyMessages.desktopModelFamily)
    precondition(updated["inferenceGatewayBaseUrl"] as? String == "http://127.0.0.1:58101/workbuddy")
    precondition(updated["defaultModelEffort"] as? String == "high")
}

func workBuddyCurlExample(model: String) -> String {
    let body = String(data: try! workBuddyJSONData([
        "model": model, "messages": [["role": "user", "content": "Hello"]], "stream": true
    ]), encoding: .utf8)!.replacingOccurrences(of: "'", with: "'\\''")
    return [
        "curl -N http://127.0.0.1:\(WorkBuddyProxy.port)\(workBuddyAPIPrefix)/chat/completions \\",
        "  -H 'Authorization: Bearer \(workBuddyAPIKey)' \\",
        "  -H 'Content-Type: application/json' \\",
        "  -d '\(body)'"
    ].joined(separator: "\n")
}

func shouldAutoCheckinWorkBuddy(_ state: WorkBuddyAccountState, lastAttempt: Double?, now: Date = Date()) -> Bool {
    let attemptedToday = lastAttempt.map {
        Calendar.current.isDate(Date(timeIntervalSince1970: $0), inSameDayAs: now)
    } ?? false
    return state.checkinActive && !state.checkedIn && !attemptedToday
}

func modelLatencyTier(_ seconds: Double) -> Int { seconds < 2 ? 0 : (seconds < 5 ? 1 : 2) }

private enum ModelLatency {
    case measuring
    case measured(Double)
    case failed(Double)
}

private final class ModelProbeButton: NSButton {
    let service: String
    let modelID: String
    private let baseTitle: String
    private let canMeasure: Bool

    init(service: String, modelID: String, title: String, canMeasure: Bool) {
        self.service = service
        self.modelID = modelID
        baseTitle = title
        self.canMeasure = canMeasure
        let font = NSFont.menuFont(ofSize: 0)
        let width = min(600, ceil(((title + " · 300.00s ✕") as NSString).size(withAttributes: [.font: font]).width + 8))
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 24))
        isBordered = false
        alignment = .left
        self.font = font
        toolTip = canMeasure ? "点击测速，会消耗少量积分" : "该模型不支持聊天测速"
        show(nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func show(_ result: ModelLatency?) {
        let suffix: String
        let color: NSColor?
        switch result {
        case .none:
            suffix = ""
            color = nil
        case .measuring:
            suffix = " · 测速中…"
            color = nil
        case .measured(let seconds):
            suffix = String(format: " · %.2fs", seconds)
            color = [.systemGreen, .systemBrown, .systemRed][modelLatencyTier(seconds)]
        case .failed(let seconds):
            suffix = String(format: " · %.2fs ✕", seconds)
            color = .systemRed
        }
        title = baseTitle + suffix
        let text = NSMutableAttributedString(string: title)
        if let color {
            text.addAttribute(.foregroundColor, value: color,
                              range: NSRange(location: (baseTitle as NSString).length,
                                             length: (suffix as NSString).length))
        }
        attributedTitle = text
        if case .measuring? = result { isEnabled = false }
        else { isEnabled = canMeasure }
    }
}

func runCommand(_ name: String, _ arguments: [String], timeout: TimeInterval? = nil,
                includeStandardError: Bool = true) throws -> String {
    guard let path = executable(named: name) else { throw QueryError.missingCLI }
    let process = Process(), output = Pipe()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.standardOutput = output
    process.standardError = output
    if !includeStandardError { process.standardError = FileHandle.nullDevice }
    var environment = ProcessInfo.processInfo.environment
    environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (environment["PATH"] ?? "")
    process.environment = environment
    try process.run()
    var timeoutTask: DispatchWorkItem?
    if let timeout {
        let task = DispatchWorkItem {
            if process.isRunning { process.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        timeoutTask = task
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: task)
    }
    defer { timeoutTask?.cancel() }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    guard process.terminationStatus == 0 else {
        throw NSError(domain: "AISubscriptionBar", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: text])
    }
    return text
}

func readQuota() throws -> Quota {
    guard let executable = codexExecutable()
    else { throw QueryError.missingCLI }
    let process = Process(), input = Pipe(), output = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = ["app-server", "-c", "analytics.enabled=false"]
    var environment = ProcessInfo.processInfo.environment
    environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (environment["PATH"] ?? "")
    process.environment = environment
    process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { throw QueryError.launch }
    let deadline = Date().addingTimeInterval(30)
    DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
        if process.isRunning { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
    defer {
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        if process.isRunning { process.terminate() }
    }
    func send(_ value: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: value)
        data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
    }
    try send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "codex_quota_bar", "version": "1.0.0"]]])
    var buffer = Data()
    var bytes = [UInt8](repeating: 0, count: 65536)
    while true {
        // Read each available RPC chunk without waiting for a full 64 KB buffer.
        let count = Darwin.read(output.fileHandleForReading.fileDescriptor, &bytes, bytes.count)
        if count < 0, errno == EINTR { continue }
        if count <= 0 { break }
        buffer.append(contentsOf: bytes.prefix(count))
        guard buffer.count < 2_000_000 else { throw QueryError.response }
        while let newline = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<newline])
            buffer.removeSubrange(...newline)
            guard let reply = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            guard let id = reply["id"] as? Int else { continue }
            if id == 1 {
                guard reply["error"] == nil else { throw QueryError.handshake }
                try send(["method": "initialized", "params": [:]])
                try send(["id": 2, "method": "account/rateLimits/read"])
            } else if id == 2 {
                guard reply["error"] == nil, let result = reply["result"] else { throw QueryError.request }
                return try JSONDecoder().decode(Quota.self, from: JSONSerialization.data(withJSONObject: result))
            }
        }
    }
    throw Date() >= deadline ? QueryError.timeout : QueryError.request
}

func readTokenUsage(_ reader: CodexTokenUsageReader, quota: Quota?, quotaObservedAt: Date?,
                    historyData: Data?, range: DateInterval? = nil,
                    sync: CodexUsageSync? = nil, device: String? = nil,
                    now: Date = Date()) throws -> (snapshot: CodexTokenUsageSnapshot, historyData: Data?) {
    var history = CodexQuotaHistory()
    var historyWarning: String?
    do { history = try CodexQuotaHistory.decode(historyData) }
    catch { historyWarning = "上一轮额度存档无法读取，已保留原存档" }
    let previousRange = history.previous?.interval
    let week = quota?.weeklyRange(now: now)
    var snapshot = try reader.read(now: now, weeklyRange: week, previousWeeklyRange: previousRange,
                                   range: range, sync: sync, device: device)
    if historyWarning == nil {
        history.recover(reader.historicalQuotaObservations())
        if let week, let observedAt = quotaObservedAt,
           let used = quota?.buckets.first?.1.windows.first(where: { $0.windowDurationMins == 10080 })?.usedPercent {
            history.observe(CodexWeeklyQuotaObservation(reset: week.end, usedPercent: used, observedAt: observedAt))
        }
        if history.previous?.interval != previousRange {
            snapshot = try reader.read(now: now, weeklyRange: week, previousWeeklyRange: history.previous?.interval,
                                       range: range, sync: sync, device: device)
        }
        snapshot.previousQuotaCycle = history.previous
    } else if let historyWarning {
        snapshot.usageWarnings.append(historyWarning)
    }
    return (snapshot, historyWarning == nil ? try JSONEncoder().encode(history) : nil)
}

private func isDarkAppearance(_ appearance: NSAppearance?) -> Bool {
    appearance?.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
}

private func lerpColor(_ a: (CGFloat, CGFloat, CGFloat), _ b: (CGFloat, CGFloat, CGFloat), t: CGFloat, alpha: CGFloat = 1) -> NSColor {
    let c = max(0, min(1, t))
    return NSColor(srgbRed: a.0 + (b.0 - a.0) * c,
                   green: a.1 + (b.1 - a.1) * c,
                   blue: a.2 + (b.2 - a.2) * c,
                   alpha: alpha)
}

/// Smoothly shifts from fresh light green (100% remaining) -> warm amber (45%) -> coral red (0%).
private func quotaConsumptionColor(remaining: Double, stale: Bool) -> NSColor {
    guard !stale else { return NSColor.secondaryLabelColor.withAlphaComponent(0.55) }
    let p = CGFloat(max(0, min(100, remaining)) / 100.0)
    let lightGreen: (CGFloat, CGFloat, CGFloat) = (0.34, 0.84, 0.56)
    let warmAmber:  (CGFloat, CGFloat, CGFloat) = (0.96, 0.72, 0.24)
    let coralRed:   (CGFloat, CGFloat, CGFloat) = (0.94, 0.30, 0.32)
    if p >= 0.45 {
        let t = (1.0 - p) / 0.55
        return lerpColor(lightGreen, warmAmber, t: t, alpha: 0.95)
    } else {
        let t = (0.45 - p) / 0.45
        return lerpColor(warmAmber, coralRed, t: t, alpha: 0.96)
    }
}

private final class VerticallyCenteredTextFieldCell: NSTextFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        var r = super.drawingRect(forBounds: rect)
        let size = cellSize(forBounds: rect)
        let delta = max(0, rect.height - size.height)
        r.origin.y += floor(delta / 2.0)
        r.size.height = ceil(size.height)
        return r
    }
}

private final class CardSurface: NSView {
    private let cornerRadius: CGFloat
    override var isOpaque: Bool { false }

    init(frame: NSRect, cornerRadius: CGFloat = 14) {
        self.cornerRadius = cornerRadius
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        updateShadow()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func updateShadow() {
        let dark = isDarkAppearance(effectiveAppearance)
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = dark ? 0.22 : 0.05
        layer?.shadowRadius = dark ? 5 : 3
        layer?.shadowOffset = CGSize(width: 0, height: -1)
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = isDarkAppearance(effectiveAppearance)
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)

        // Clean, airy frosted glass fill (lets macOS native menu/window blur breathe through)
        let topFill = dark ? NSColor(white: 1.0, alpha: 0.10) : NSColor(white: 1.0, alpha: 0.68)
        let botFill = dark ? NSColor(white: 1.0, alpha: 0.04) : NSColor(white: 0.98, alpha: 0.44)
        if let grad = NSGradient(starting: topFill, ending: botFill) {
            grad.draw(in: path, angle: -90)
        }

        // Subtle top-edge specular catch line
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        let rimRect = NSRect(x: rect.minX + cornerRadius * 0.4, y: rect.maxY - 1.0,
                             width: max(0, rect.width - cornerRadius * 0.8), height: 1.0)
        let rimColor = dark ? NSColor.white.withAlphaComponent(0.24) : NSColor.white.withAlphaComponent(0.90)
        if let rim = NSGradient(colorsAndLocations: (rimColor.withAlphaComponent(0), 0.0),
                                (rimColor, 0.25), (rimColor, 0.75),
                                (rimColor.withAlphaComponent(0), 1.0)) {
            rim.draw(in: rimRect, angle: 0)
        }
        NSGraphicsContext.restoreGraphicsState()

        // Hairline glass border
        (dark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.08)).setStroke()
        path.lineWidth = 0.65
        path.stroke()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateShadow()
        needsDisplay = true
    }
}

private final class GlassProgressBar: NSView {
    private let progress: Double
    private let stale: Bool
    override var isOpaque: Bool { false }

    init(frame: NSRect, progress: Double, stale: Bool) {
        self.progress = max(0, min(100, progress))
        self.stale = stale
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let dark = isDarkAppearance(effectiveAppearance)
        let r = bounds.height / 2
        let track = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), xRadius: r, yRadius: r)
        (dark ? NSColor.white.withAlphaComponent(0.10) : NSColor.black.withAlphaComponent(0.07)).setFill()
        track.fill()
        (dark ? NSColor.white.withAlphaComponent(0.10) : NSColor.black.withAlphaComponent(0.05)).setStroke()
        track.lineWidth = 0.5
        track.stroke()

        guard progress > 0 else { return }
        let fillWidth = max(bounds.height, bounds.width * CGFloat(progress / 100.0))
        let fillRect = NSRect(x: 0, y: 0, width: min(bounds.width, fillWidth), height: bounds.height)
        let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: r, yRadius: r)
        let startColor: NSColor
        let endColor: NSColor
        if stale {
            startColor = NSColor.secondaryLabelColor.withAlphaComponent(0.45)
            endColor = NSColor.secondaryLabelColor.withAlphaComponent(0.30)
        } else {
            // Light mint green when full, progressively shifting toward amber & coral red as consumed
            startColor = quotaConsumptionColor(remaining: min(100, progress + 18), stale: false)
            endColor = quotaConsumptionColor(remaining: progress, stale: false)
        }
        if let gradient = NSGradient(starting: startColor, ending: endColor) {
            gradient.draw(in: fillPath, angle: 0)
        }
        // Delicate top specular sheen
        let glossRect = NSRect(x: 1, y: bounds.midY, width: max(0, fillRect.width - 2), height: bounds.height * 0.40)
        let gloss = NSBezierPath(roundedRect: glossRect, xRadius: glossRect.height / 2, yRadius: glossRect.height / 2)
        NSColor.white.withAlphaComponent(stale ? 0.12 : 0.28).setFill()
        gloss.fill()
    }
}

private final class StatusDotView: NSView {
    private let dotColor: NSColor
    override var isOpaque: Bool { false }

    init(frame: NSRect, color: NSColor) {
        self.dotColor = color
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn: bounds)
        dotColor.setFill()
        circle.fill()
    }
}

private final class GlassPillLabel: NSTextField {
    convenience init(pillText: String) {
        self.init(frame: .zero)
        cell = VerticallyCenteredTextFieldCell(textCell: pillText)
        isEditable = false
        isSelectable = false
        isBezeled = false
        drawsBackground = false
        lineBreakMode = .byTruncatingTail
        alignment = .center
        stringValue = pillText
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updatePillStyle()
    }

    func updatePillStyle() {
        let dark = isDarkAppearance(effectiveAppearance)
        wantsLayer = true
        layer?.cornerRadius = bounds.height / 2
        layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(dark ? 0.20 : 0.11).cgColor
        layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(dark ? 0.38 : 0.24).cgColor
        layer?.borderWidth = 0.75
    }
}

private final class GlassTabButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class GlassTabBar: NSView {
    var selectedSegment: Int = 0
    private weak var actionTarget: AnyObject?
    private var actionSelector: Selector?
    private var buttons: [GlassTabButton] = []
    private let indicator = NSView()
    private var segmentFrames: [NSRect] = []
    override var isOpaque: Bool { false }

    init(frame: NSRect, labels: [String], selected: Int, target: AnyObject, action: Selector) {
        self.selectedSegment = max(0, min(max(0, labels.count - 1), selected))
        self.actionTarget = target
        self.actionSelector = action
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.masksToBounds = false

        let pad: CGFloat = 3
        let innerWidth = frame.width - pad * 2
        let innerHeight = frame.height - pad * 2
        let fontSize: CGFloat = labels.count >= 5 ? 10.5 : (labels.count == 4 ? 11.5 : 12.0)
        let font = NSFont.systemFont(ofSize: fontSize, weight: .medium)
        let rawWidths = labels.map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) + 12 }
        let sumRaw = max(1, rawWidths.reduce(0, +))
        let extra = max(0, innerWidth - sumRaw) / CGFloat(max(1, labels.count))
        let scale = sumRaw > innerWidth ? innerWidth / sumRaw : 1.0

        var x = pad
        for (i, raw) in rawWidths.enumerated() {
            let w = (i == labels.count - 1) ? max(24, frame.width - pad - x) : floor(raw * scale + extra)
            segmentFrames.append(NSRect(x: x, y: pad, width: w, height: innerHeight))
            x += w
        }

        indicator.wantsLayer = true
        indicator.layer?.cornerRadius = 8.5
        indicator.layer?.masksToBounds = false
        if selectedSegment < segmentFrames.count {
            indicator.frame = segmentFrames[selectedSegment]
        }
        addSubview(indicator)

        for (i, title) in labels.enumerated() {
            let btn = GlassTabButton(frame: segmentFrames[i])
            btn.isBordered = false
            btn.title = title
            btn.font = font
            btn.alignment = .center
            btn.tag = i
            btn.target = self
            btn.action = #selector(tabClicked(_:))
            btn.setButtonType(.momentaryChange)
            addSubview(btn)
            buttons.append(btn)
        }
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func tabClicked(_ sender: NSButton) {
        let idx = sender.tag
        guard idx >= 0, idx < segmentFrames.count, idx != selectedSegment else { return }
        selectedSegment = idx
        updateButtonTitles()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            ctx.allowsImplicitAnimation = true
            self.indicator.animator().frame = self.segmentFrames[idx]
        }
        if let target = actionTarget, let sel = actionSelector {
            _ = target.perform(sel, with: self)
        }
    }

    private func updateButtonTitles() {
        let fontSize: CGFloat = buttons.count >= 5 ? 10.5 : (buttons.count == 4 ? 11.5 : 12.0)
        for (i, btn) in buttons.enumerated() {
            let active = (i == selectedSegment)
            let weight: NSFont.Weight = active ? .semibold : .medium
            let color: NSColor = active ? .labelColor : .secondaryLabelColor
            let p = NSMutableParagraphStyle()
            p.alignment = .center
            btn.attributedTitle = NSAttributedString(string: btn.title, attributes: [
                .font: NSFont.systemFont(ofSize: fontSize, weight: weight),
                .foregroundColor: color,
                .paragraphStyle: p
            ])
        }
    }

    private func updateAppearance() {
        let dark = isDarkAppearance(effectiveAppearance)
        indicator.layer?.backgroundColor = dark
            ? NSColor(white: 1.0, alpha: 0.18).cgColor
            : NSColor(white: 1.0, alpha: 0.92).cgColor
        indicator.layer?.borderColor = dark
            ? NSColor.white.withAlphaComponent(0.24).cgColor
            : NSColor.black.withAlphaComponent(0.06).cgColor
        indicator.layer?.borderWidth = 0.6
        indicator.layer?.shadowColor = NSColor.black.cgColor
        indicator.layer?.shadowOpacity = dark ? 0.25 : 0.10
        indicator.layer?.shadowRadius = 2.5
        indicator.layer?.shadowOffset = CGSize(width: 0, height: -0.8)
        updateButtonTitles()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = isDarkAppearance(effectiveAppearance)
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 11, yRadius: 11)
        (dark ? NSColor.white.withAlphaComponent(0.07) : NSColor.black.withAlphaComponent(0.055)).setFill()
        path.fill()
        (dark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.07)).setStroke()
        path.lineWidth = 0.6
        path.stroke()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }
}

private func applyGlassBackdrop(to window: NSWindow) {
    window.titlebarAppearsTransparent = false
    window.isOpaque = true
    window.backgroundColor = .windowBackgroundColor
    guard let content = window.contentView else { return }
    let backdrop = NSVisualEffectView(frame: content.bounds)
    backdrop.material = .windowBackground
    backdrop.blendingMode = .behindWindow
    backdrop.state = .active
    backdrop.autoresizingMask = [.width, .height]
    content.addSubview(backdrop, positioned: .below, relativeTo: content.subviews.first)
}

private func glassIconBadge(_ name: String, frame: NSRect, color: NSColor = .controlAccentColor) -> NSView {
    let container = CardSurface(frame: frame, cornerRadius: 11)
    let icon = symbol(name, frame: NSRect(x: 6, y: 6, width: frame.width - 12, height: frame.height - 12), color: color)
    container.addSubview(icon)
    return container
}

private func centeredLabel(_ text: String, frame: NSRect, size: CGFloat = 13,
                           weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
    let field = NSTextField(frame: frame)
    field.cell = VerticallyCenteredTextFieldCell(textCell: text)
    field.isEditable = false
    field.isSelectable = false
    field.isBezeled = false
    field.drawsBackground = false
    field.font = .systemFont(ofSize: size, weight: weight)
    field.textColor = color
    field.lineBreakMode = .byTruncatingTail
    field.stringValue = text
    return field
}

private func label(_ text: String, frame: NSRect, size: CGFloat = 13,
                   weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.frame = frame
    field.font = .systemFont(ofSize: size, weight: weight)
    field.textColor = color
    field.lineBreakMode = .byTruncatingTail
    return field
}

private func symbol(_ name: String, frame: NSRect, color: NSColor = .controlAccentColor) -> NSImageView {
    let image = NSImageView(frame: frame)
    image.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
    image.contentTintColor = color
    image.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 20, weight: .medium)
    return image
}

func menuInfo(_ text: String) -> NSView {
    let field = NSTextField(wrappingLabelWithString: text)
    field.font = .systemFont(ofSize: 12)
    field.textColor = .secondaryLabelColor
    field.preferredMaxLayoutWidth = 292
    let height = ceil(field.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: 292, height: 10_000)).height)
    field.frame = NSRect(x: 14, y: 4, width: 292, height: height)
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: height + 8))
    view.addSubview(field)
    return view
}

func quotaHeading(_ name: String, plan: String?) -> NSView {
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 40))
    let title = centeredLabel(name, frame: NSRect(x: 14, y: 8, width: plan == nil ? 292 : 196, height: 24), size: 18, weight: .bold)
    title.toolTip = name
    view.addSubview(title)
    if let plan {
        let normalized = plan.replacingOccurrences(of: "_", with: "").lowercased()
        let text: String
        if normalized == "prolite" { text = "ProLite" }
        else if plan.rangeOfCharacter(from: .uppercaseLetters) != nil { text = plan }
        else { text = plan.capitalized }
        let badge = GlassPillLabel(pillText: text)
        badge.font = .systemFont(ofSize: 11.5, weight: .semibold)
        badge.textColor = .controlAccentColor
        let pillWidth = min(98, max(54, ceil(badge.intrinsicContentSize.width) + 20))
        badge.frame = NSRect(x: 306 - pillWidth, y: 10, width: pillWidth, height: 20)
        badge.toolTip = text
        badge.updatePillStyle()
        view.addSubview(badge)
    }
    return view
}

func quotaRow(_ window: Window, stale: Bool) -> NSView {
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 90))
    let card = CardSurface(frame: NSRect(x: 12, y: 4, width: 296, height: 82), cornerRadius: 14)
    view.addSubview(card)
    let title = centeredLabel("\(window.label)额度", frame: NSRect(x: 26, y: 58, width: 170, height: 18), weight: .semibold)
    let value = centeredLabel("\(window.remaining)%", frame: NSRect(x: 198, y: 50, width: 96, height: 28), size: 24, weight: .bold)
    value.font = .monospacedDigitSystemFont(ofSize: 24, weight: .bold)
    value.alignment = .right
    value.textColor = stale ? .secondaryLabelColor : window.remaining <= 15 ? quotaConsumptionColor(remaining: Double(window.remaining), stale: false) : .labelColor
    value.setAccessibilityLabel("\(window.label)额度剩余 \(window.remaining)%" + (stale ? "，上次结果" : ""))
    let dotColor = quotaConsumptionColor(remaining: Double(window.remaining), stale: stale)
    let dot = StatusDotView(frame: NSRect(x: 26, y: 45, width: 6, height: 6), color: dotColor)
    let remaining = centeredLabel(stale ? "上次结果" : "剩余额度", frame: NSRect(x: 36, y: 41, width: 160, height: 14), size: 10.5, color: .secondaryLabelColor)
    let bar = GlassProgressBar(frame: NSRect(x: 26, y: 27, width: 268, height: 8), progress: Double(window.remaining), stale: stale)
    bar.setAccessibilityLabel("\(window.label)额度剩余百分比")
    let reset: String
    if let timestamp = window.resetsAt {
        let formatter = DateFormatter()
        formatter.dateFormat = "M月d日 HH:mm"
        reset = "\(formatter.string(from: Date(timeIntervalSince1970: timestamp))) 重置"
    } else { reset = "重置时间暂不可用" }
    let subtitle = centeredLabel(reset, frame: NSRect(x: 26, y: 9, width: 268, height: 14), size: 10.5, color: .secondaryLabelColor)
    [title, value, dot, remaining, bar, subtitle].forEach { view.addSubview($0) }
    return view
}

private final class CircularProgressRing: NSView {
    private let progress: Double
    private let stale: Bool
    override var isOpaque: Bool { false }

    init(frame: NSRect, progress: Double, stale: Bool) {
        self.progress = max(0, min(100, progress))
        self.stale = stale
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let dark = isDarkAppearance(effectiveAppearance)
        let lineWidth: CGFloat = 4.2
        let radius = min(bounds.width, bounds.height) / 2 - lineWidth / 2 - 0.5
        let center = NSPoint(x: bounds.midX, y: bounds.midY)

        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360, clockwise: false)
        track.lineWidth = lineWidth
        (dark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.08)).setStroke()
        track.stroke()

        guard progress > 0 else { return }
        let sweep = CGFloat(progress / 100.0) * 360.0
        let arc = NSBezierPath()
        arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - sweep, clockwise: true)
        arc.lineWidth = lineWidth
        arc.lineCapStyle = .round
        quotaConsumptionColor(remaining: progress, stale: stale).setStroke()
        arc.stroke()
    }
}

func claudeRingQuotaRow(_ windows: [Window], stale: Bool) -> NSView {
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 92))
    let card = CardSurface(frame: NSRect(x: 12, y: 4, width: 296, height: 84), cornerRadius: 14)
    view.addSubview(card)
    let title = centeredLabel("Claude", frame: NSRect(x: 24, y: 66, width: 150, height: 16), size: 11.5, weight: .semibold, color: .secondaryLabelColor)
    view.addSubview(title)
    if stale {
        let staleLabel = centeredLabel("上次结果", frame: NSRect(x: 196, y: 66, width: 100, height: 16), size: 10, color: .secondaryLabelColor)
        staleLabel.alignment = .right
        view.addSubview(staleLabel)
    }
    let formatter = DateFormatter()
    formatter.dateFormat = "M/d HH:mm"
    for (index, window) in windows.prefix(2).enumerated() {
        let originX: CGFloat = index == 0 ? 24 : 164
        let ring = CircularProgressRing(frame: NSRect(x: originX, y: 14, width: 42, height: 42), progress: Double(window.remaining), stale: stale)
        ring.setAccessibilityLabel("Claude \(window.label)额度剩余 \(window.remaining)%")
        let pct = centeredLabel("\(window.remaining)%", frame: NSRect(x: originX, y: 14, width: 42, height: 42), size: 10.5, weight: .bold)
        pct.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .bold)
        pct.alignment = .center
        pct.textColor = stale ? .secondaryLabelColor : (window.remaining <= 15 ? quotaConsumptionColor(remaining: Double(window.remaining), stale: false) : .labelColor)
        let labelTitle = centeredLabel("\(window.label)额度", frame: NSRect(x: originX + 48, y: 36, width: 84, height: 16), size: 11.5, weight: .semibold)
        let resetText: String
        if let timestamp = window.resetsAt {
            resetText = "\(formatter.string(from: Date(timeIntervalSince1970: timestamp))) 重置"
        } else {
            resetText = "暂无重置时间"
        }
        let resetLabel = centeredLabel(resetText, frame: NSRect(x: originX + 48, y: 18, width: 84, height: 14), size: 10, color: .secondaryLabelColor)
        [ring, pct, labelTitle, resetLabel].forEach { view.addSubview($0) }
    }
    return view
}

func providerSwitcherView(selected: QuotaProvider, providers: [QuotaProvider], target: AnyObject, action: Selector) -> NSView {
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 40))
    let selectedIndex = providers.firstIndex(of: selected) ?? 0
    let tabBar = GlassTabBar(frame: NSRect(x: 10, y: 4, width: 300, height: 32),
                             labels: providers.map(\.displayName),
                             selected: selectedIndex,
                             target: target,
                             action: action)
    tabBar.setAccessibilityLabel("切换额度服务")
    view.addSubview(tabBar)
    return view
}

private var cachedStatusBarIcons: [QuotaProvider: NSImage] = [:]

func providerStatusBarIcon(for provider: QuotaProvider) -> NSImage {
    if let cached = cachedStatusBarIcons[provider] { return cached }
    let size = NSSize(width: 15, height: 15)
    let image = NSImage(size: size, flipped: false) { rect in
        NSColor.black.set()
        let cx = rect.midX
        let cy = rect.midY
        switch provider {
        case .codex:
            // OpenAI 6-petal interlocking blossom mark
            let petalCount = 6
            let orbit: CGFloat = 2.6
            let w: CGFloat = 3.1
            let h: CGFloat = 5.4
            for i in 0..<petalCount {
                let angle = CGFloat(i) * (.pi / 3.0)
                NSGraphicsContext.saveGraphicsState()
                let t = NSAffineTransform()
                t.translateX(by: cx, yBy: cy)
                t.rotate(byRadians: angle)
                t.concat()
                let petal = NSBezierPath(roundedRect: NSRect(x: -w / 2 + 1.15, y: orbit - 1.5, width: w, height: h),
                                         xRadius: w / 2, yRadius: w / 2)
                petal.lineWidth = 1.2
                petal.stroke()
                NSGraphicsContext.restoreGraphicsState()
            }
        case .gemini, .colab:
            // Gemini 4-point sparkle star
            let r: CGFloat = 6.5
            let c: CGFloat = 1.15
            let star = NSBezierPath()
            star.move(to: NSPoint(x: cx, y: cy + r))
            star.curve(to: NSPoint(x: cx + r, y: cy),
                       controlPoint1: NSPoint(x: cx + c * 0.4, y: cy + c * 1.4),
                       controlPoint2: NSPoint(x: cx + c * 1.4, y: cy + c * 0.4))
            star.curve(to: NSPoint(x: cx, y: cy - r),
                       controlPoint1: NSPoint(x: cx + c * 1.4, y: cy - c * 0.4),
                       controlPoint2: NSPoint(x: cx + c * 0.4, y: cy - c * 1.4))
            star.curve(to: NSPoint(x: cx - r, y: cy),
                       controlPoint1: NSPoint(x: cx - c * 0.4, y: cy - c * 1.4),
                       controlPoint2: NSPoint(x: cx - c * 1.4, y: cy - c * 0.4))
            star.curve(to: NSPoint(x: cx, y: cy + r),
                       controlPoint1: NSPoint(x: cx - c * 1.4, y: cy + c * 0.4),
                       controlPoint2: NSPoint(x: cx - c * 0.4, y: cy + c * 1.4))
            star.close()
            star.fill()
        case .antigravity:
            // Official Google Antigravity silhouette: narrow parabolic crown + S-curve flared bell tips
            let mark = NSBezierPath()
            mark.move(to: NSPoint(x: cx, y: 13.5))
            mark.curve(to: NSPoint(x: 10.3, y: 7.4),
                       controlPoint1: NSPoint(x: 9.5, y: 13.5),
                       controlPoint2: NSPoint(x: 9.9, y: 9.6))
            mark.curve(to: NSPoint(x: 13.1, y: 2.3),
                       controlPoint1: NSPoint(x: 10.8, y: 5.1),
                       controlPoint2: NSPoint(x: 12.1, y: 3.1))
            mark.curve(to: NSPoint(x: 12.0, y: 1.8),
                       controlPoint1: NSPoint(x: 13.3, y: 1.9),
                       controlPoint2: NSPoint(x: 12.6, y: 1.6))
            mark.curve(to: NSPoint(x: cx, y: 6.4),
                       controlPoint1: NSPoint(x: 10.4, y: 2.6),
                       controlPoint2: NSPoint(x: 9.5, y: 6.4))
            mark.curve(to: NSPoint(x: 3.0, y: 1.8),
                       controlPoint1: NSPoint(x: 5.5, y: 6.4),
                       controlPoint2: NSPoint(x: 4.6, y: 2.6))
            mark.curve(to: NSPoint(x: 1.9, y: 2.3),
                       controlPoint1: NSPoint(x: 2.4, y: 1.6),
                       controlPoint2: NSPoint(x: 1.7, y: 1.9))
            mark.curve(to: NSPoint(x: 4.7, y: 7.4),
                       controlPoint1: NSPoint(x: 2.9, y: 3.1),
                       controlPoint2: NSPoint(x: 4.2, y: 5.1))
            mark.curve(to: NSPoint(x: cx, y: 13.5),
                       controlPoint1: NSPoint(x: 5.1, y: 9.6),
                       controlPoint2: NSPoint(x: 5.5, y: 13.5))
            mark.close()
            mark.fill()
        case .workBuddy:
            // Official WorkBuddy silhouette: rounded square with tilted cat-eared bot peeking from bottom-right
            NSGraphicsContext.saveGraphicsState()
            let squircle = NSBezierPath(roundedRect: NSRect(x: 1.2, y: 1.2, width: 12.6, height: 12.6), xRadius: 3.2, yRadius: 3.2)
            squircle.addClip()
            NSColor.black.setFill()
            squircle.fill()

            // Transform into tilted bot coordinates centered near bottom-right
            let t = NSAffineTransform()
            t.translateX(by: 9.4, yBy: 4.8)
            t.rotate(byDegrees: 28)
            t.concat()

            // Carve out the cat-eared head silhouette (transparent gap)
            NSGraphicsContext.current?.compositingOperation = .clear
            let headCutout = NSBezierPath()
            headCutout.move(to: NSPoint(x: -6.8, y: -5.0))
            headCutout.line(to: NSPoint(x: -5.8, y: 2.2))
            // Left cat ear
            headCutout.line(to: NSPoint(x: -5.2, y: 5.4))
            headCutout.curve(to: NSPoint(x: -2.4, y: 4.1),
                             controlPoint1: NSPoint(x: -4.2, y: 5.2),
                             controlPoint2: NSPoint(x: -3.2, y: 4.5))
            // Forehead bridge
            headCutout.curve(to: NSPoint(x: 2.2, y: 4.1),
                             controlPoint1: NSPoint(x: -0.9, y: 4.4),
                             controlPoint2: NSPoint(x: 0.7, y: 4.4))
            // Right cat ear
            headCutout.curve(to: NSPoint(x: 4.9, y: 5.6),
                             controlPoint1: NSPoint(x: 3.1, y: 4.6),
                             controlPoint2: NSPoint(x: 4.2, y: 5.4))
            headCutout.line(to: NSPoint(x: 5.8, y: 1.8))
            headCutout.line(to: NSPoint(x: 6.8, y: -5.0))
            headCutout.close()
            headCutout.fill()

            // Fill back the rounded face/visor inside the cutout
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.black.setFill()
            let visor = NSBezierPath(roundedRect: NSRect(x: -4.4, y: -3.6, width: 8.8, height: 6.0), xRadius: 2.3, yRadius: 2.3)
            visor.fill()

            // Carve out the two cute vertical pill eyes
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(roundedRect: NSRect(x: -2.35, y: -1.1, width: 1.45, height: 2.7), xRadius: 0.72, yRadius: 0.72).fill()
            NSBezierPath(roundedRect: NSRect(x: 0.90, y: -1.1, width: 1.45, height: 2.7), xRadius: 0.72, yRadius: 0.72).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        return true
    }
    image.isTemplate = true
    cachedStatusBarIcons[provider] = image
    return image
}

func colabQuotaRow(_ colab: ColabQuota, stale: Bool) -> NSView {
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 90))
    let card = CardSurface(frame: NSRect(x: 12, y: 4, width: 296, height: 82), cornerRadius: 14)
    view.addSubview(card)
    let title = centeredLabel("算力单元余额", frame: NSRect(x: 26, y: 58, width: 130, height: 18), weight: .semibold)
    let value = centeredLabel(colab.balanceText, frame: NSRect(x: 158, y: 52, width: 136, height: 26), size: 20, weight: .bold)
    value.font = .monospacedDigitSystemFont(ofSize: 20, weight: .bold)
    value.alignment = .right
    value.textColor = stale ? .secondaryLabelColor : colab.remainingPercent <= 15 ? quotaConsumptionColor(remaining: Double(colab.remainingPercent), stale: false) : .labelColor
    value.setAccessibilityLabel("Colab 算力单元剩余 \(colab.balanceText)")
    let dotColor = quotaConsumptionColor(remaining: Double(colab.remainingPercent), stale: stale)
    let dot = StatusDotView(frame: NSRect(x: 26, y: 45, width: 6, height: 6), color: dotColor)
    let subText = stale ? "上次结果" : "剩余 \(colab.remainingPercent)%（基准 \(Int(colab.baselineUnits)) CU）"
    let remaining = centeredLabel(subText, frame: NSRect(x: 36, y: 41, width: 258, height: 14), size: 10.5, color: .secondaryLabelColor)
    let bar = GlassProgressBar(frame: NSRect(x: 26, y: 27, width: 268, height: 8), progress: Double(colab.remainingPercent), stale: stale)
    bar.setAccessibilityLabel("Colab 算力单元剩余百分比")
    let footer = centeredLabel("\(colab.rateText) · 活跃实例 \(colab.activeAssignments)", frame: NSRect(x: 26, y: 9, width: 268, height: 14), size: 10.5, color: .secondaryLabelColor)
    [title, value, dot, remaining, bar, footer].forEach { view.addSubview($0) }
    return view
}

func flowQuotaRow(_ flow: FlowQuota, stale: Bool) -> NSView {
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 90))
    let card = CardSurface(frame: NSRect(x: 12, y: 4, width: 296, height: 82), cornerRadius: 14)
    view.addSubview(card)
    let title = centeredLabel("Flow 积分余额", frame: NSRect(x: 26, y: 58, width: 130, height: 18), weight: .semibold)
    let value = centeredLabel(flow.balanceText, frame: NSRect(x: 158, y: 52, width: 136, height: 26), size: 20, weight: .bold)
    value.font = .monospacedDigitSystemFont(ofSize: 20, weight: .bold)
    value.alignment = .right
    value.textColor = stale ? .secondaryLabelColor : flow.remainingPercent <= 15 ? quotaConsumptionColor(remaining: Double(flow.remainingPercent), stale: false) : .labelColor
    value.setAccessibilityLabel("Google Flow 剩余 \(flow.balanceText)")
    let dotColor = quotaConsumptionColor(remaining: Double(flow.remainingPercent), stale: stale)
    let dot = StatusDotView(frame: NSRect(x: 26, y: 45, width: 6, height: 6), color: dotColor)
    let subText = stale ? "上次结果" : "剩余 \(flow.remainingPercent)%（月度 \(flow.baselineCredits.formatted(.number)) + 每日 50）"
    let remaining = centeredLabel(subText, frame: NSRect(x: 36, y: 41, width: 258, height: 14), size: 10.5, color: .secondaryLabelColor)
    let bar = GlassProgressBar(frame: NSRect(x: 26, y: 27, width: 268, height: 8), progress: Double(flow.remainingPercent), stale: stale)
    bar.setAccessibilityLabel("Google Flow 积分剩余百分比")
    let resetText: String
    if let timestamp = flow.resetsAt {
        let formatter = DateFormatter()
        formatter.dateFormat = "M月d日 HH:mm"
        resetText = "\(formatter.string(from: Date(timeIntervalSince1970: timestamp))) 月度重置"
    } else {
        resetText = "月度重置时间暂不可用"
    }
    let footer = centeredLabel(resetText, frame: NSRect(x: 26, y: 9, width: 268, height: 14), size: 10.5, color: .secondaryLabelColor)
    [title, value, dot, remaining, bar, footer].forEach { view.addSubview($0) }
    return view
}

func flowMusicQuotaRow(_ music: FlowMusicQuota, stale: Bool) -> NSView {
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 90))
    let card = CardSurface(frame: NSRect(x: 12, y: 4, width: 296, height: 82), cornerRadius: 14)
    view.addSubview(card)
    let title = centeredLabel("Flow Music 积分", frame: NSRect(x: 26, y: 58, width: 130, height: 18), weight: .semibold)
    let value = centeredLabel(music.balanceText, frame: NSRect(x: 158, y: 52, width: 136, height: 26), size: 20, weight: .bold)
    value.font = .monospacedDigitSystemFont(ofSize: 20, weight: .bold)
    value.alignment = .right
    value.textColor = stale ? .secondaryLabelColor : music.remainingPercent <= 15 ? quotaConsumptionColor(remaining: Double(music.remainingPercent), stale: false) : .labelColor
    value.setAccessibilityLabel("Flow Music 剩余 \(music.balanceText)")
    let dotColor = quotaConsumptionColor(remaining: Double(music.remainingPercent), stale: stale)
    let dot = StatusDotView(frame: NSRect(x: 26, y: 45, width: 6, height: 6), color: dotColor)
    let dailyText = music.dailyFreeCredits.map { " + 每日 \($0)" } ?? ""
    let subText = stale ? "上次结果" : "剩余 \(music.remainingPercent)%（月度 \(music.baselineCredits.formatted(.number))\(dailyText)）"
    let remaining = centeredLabel(subText, frame: NSRect(x: 36, y: 41, width: 258, height: 14), size: 10.5, color: .secondaryLabelColor)
    let bar = GlassProgressBar(frame: NSRect(x: 26, y: 27, width: 268, height: 8), progress: Double(music.remainingPercent), stale: stale)
    bar.setAccessibilityLabel("Flow Music 积分剩余百分比")
    let footerText: String
    if let refillAt = music.lastRefillAt {
        let formatter = DateFormatter()
        formatter.dateFormat = "M月d日 HH:mm"
        footerText = "\(formatter.string(from: Date(timeIntervalSince1970: refillAt))) 月度补充"
    } else {
        footerText = "来自 www.flowmusic.app"
    }
    let footer = centeredLabel(footerText, frame: NSRect(x: 26, y: 9, width: 268, height: 14), size: 10.5, color: .secondaryLabelColor)
    [title, value, dot, remaining, bar, footer].forEach { view.addSubview($0) }
    return view
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSTextFieldDelegate, SPUUpdaterDelegate {
    lazy var updaterController = SPUStandardUpdaterController(startingUpdater: true,
                                                         updaterDelegate: self,
                                                         userDriverDelegate: nil)

    func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        let key = CodexTokenPricing.feedKey
        guard let catalog = appcast.items.lazy.compactMap({ $0.propertiesDictionary[key] as? String }).first,
              catalog.utf8.count <= 262_144 else { return }
        let bytes = Data(catalog.utf8)
        guard UserDefaults.standard.data(forKey: key) != bytes,
              CodexTokenPricing.decodeCatalog(bytes) != nil else { return }
        UserDefaults.standard.set(bytes, forKey: key)
        refreshTokenUsage()
    }
    let workBuddyAccounts = WorkBuddyAccountPool()
    lazy var workBuddyClient = WorkBuddyClient(accounts: workBuddyAccounts)
    lazy var workBuddyProxy = WorkBuddyProxy(client: workBuddyClient)
    var status: NSStatusItem!
    var quota: Quota?
    var updated: Date?
    var error: String?
    var refreshing = false
    var geminiQuota: Quota?
    var geminiUpdated: Date?
    var geminiError: String?
    var geminiRefreshing = false
    var antigravityQuota: Quota?
    var antigravityUpdated: Date?
    var antigravityError: String?
    var antigravityRefreshing = false
    var colabQuota: ColabQuota?
    var colabUpdated: Date?
    var colabError: String?
    var colabRefreshing = false
    var flowQuota: FlowQuota?
    var flowUpdated: Date?
    var flowError: String?
    var flowRefreshing = false
    var flowMusicQuota: FlowMusicQuota?
    var flowMusicUpdated: Date?
    var flowMusicError: String?
    var flowMusicRefreshing = false
    private let tokenUsageReader = CodexTokenUsageReader()
    private let tokenUsageQueue = DispatchQueue(label: "local.aisubscriptionbar.token-usage", qos: .utility)
    private lazy var usageSync = CodexUsageSync()
    private var tokenUsage: CodexTokenUsageSnapshot?
    private var tokenUsageError: String?
    private var tokenUsageBusy = false
    private var tokenUsageRange: DateInterval?
    private let antigravityUsageReader = AntigravityTokenUsageReader()
    private let antigravityUsageQueue = DispatchQueue(label: "local.aisubscriptionbar.antigravity-usage", qos: .utility)
    private lazy var antigravityUsageSync = CodexUsageSync(cloud: AntigravityTokenUsageReader.cloudDirectory, cache: AntigravityTokenUsageReader.cacheDirectory)
    var antigravityTokenUsage: CodexTokenUsageSnapshot?
    var antigravityTokenUsageError: String?
    var antigravityTokenUsageBusy = false
    var antigravityTokenUsageRange: DateInterval?
    private var tokenDateWindow: NSWindow?
    private var tokenStartPicker: NSDatePicker?
    private var tokenEndPicker: NSDatePicker?
    var timer: Timer?
    var backgroundTimer: Timer?
    var workBuddyTimer: Timer?
    var settingsWindow: NSWindow?
    var intervalField: NSTextField?
    var codexEnabledButton: NSButton?
    var geminiEnabledButton: NSButton?
    var antigravityEnabledButton: NSButton?
    var workBuddyEnabledButton: NSButton?
    var usageCloudEnabledButton: NSButton?
    var colabEnabledButton: NSButton?
    var chromeCookieEnabledButton: NSButton?
    var googleCookieField: NSTextField?
    var colabBaselineField: NSTextField?
    var checkUpdatesButton: NSButton?
    var settingsSaveButton: NSButton?
    var workBuddyState: WorkBuddyAccountState?
    var workBuddyUpdated: Date?
    var workBuddyModels: [WorkBuddyModel] = []
    var workBuddyError: String?
    var workBuddyBusy = false
    var workBuddyLoggingIn = false
    var workBuddyLoginCancelled = false
    var t3CodeBusy = false
    private var lastWorkBuddyBackgroundRefresh: Date?
    private let workBuddyBackgroundInterval: TimeInterval = 300
    private var lastProviderRefresh: [QuotaProvider: Date] = [:]
    private let inactiveBackgroundInterval: TimeInterval = 600
    private var modelLatencies: [String: ModelLatency] = [:]
    private var menuTracking = false
    private var allowLiveMenuUpdate = false
    var featureDefaults = UserDefaults.standard
    let importQueue = DispatchQueue(label: "local.aisubscriptionbar.t3-import")
    var codexEnabled: Bool {
        (featureDefaults.object(forKey: "codexEnabled") as? Bool) ?? true
    }
    var geminiEnabled: Bool {
        (featureDefaults.object(forKey: "geminiEnabled") as? Bool) ?? true
    }
    var antigravityEnabled: Bool {
        (featureDefaults.object(forKey: "antigravityEnabled") as? Bool) ?? true
    }
    var colabEnabled: Bool {
        (featureDefaults.object(forKey: "colabEnabled") as? Bool) ?? true
    }
    var workBuddyEnabled: Bool {
        featureDefaults.bool(forKey: "workBuddyEnabled")
    }
    var availableProviders: [QuotaProvider] {
        var list: [QuotaProvider] = []
        if codexEnabled { list.append(.codex) }
        if geminiEnabled { list.append(.gemini) }
        if antigravityEnabled { list.append(.antigravity) }
        if workBuddyEnabled { list.append(.workBuddy) }
        return list.isEmpty ? [.codex] : list
    }
    var activeProvider: QuotaProvider {
        get {
            let available = availableProviders
            if let saved = QuotaProvider(rawValue: featureDefaults.string(forKey: QuotaProvider.defaultsKey) ?? "") {
                if saved == .colab, available.contains(.antigravity) { return .antigravity }
                if available.contains(saved) { return saved }
            }
            return available.first ?? .codex
        }
        set { featureDefaults.set(newValue.rawValue, forKey: QuotaProvider.defaultsKey) }
    }
    var chromeCookieEnabled: Bool {
        (featureDefaults.object(forKey: "chromeCookieEnabled") as? Bool) ?? true
    }
    var googleCookie: String {
        featureDefaults.string(forKey: "googleCookie") ?? ""
    }
    var colabBaselineUnits: Double {
        let saved = featureDefaults.double(forKey: "colabBaselineUnits")
        return saved <= 0 ? ColabQuotaReader.defaultBaselineUnits : min(10000, max(10, saved))
    }
    var usageCloudEnabled: Bool { featureDefaults.bool(forKey: "usageCloudEnabled") }
    private var usageDevice: String? { featureDefaults.string(forKey: "usageDevice") }
    private var antigravityUsageDevice: String? { featureDefaults.string(forKey: "antigravityUsageDevice") }
    var workBuddyRouteAvailable: Bool { workBuddyEnabled && workBuddyCLIInstalled }
    var autoCheckin: Bool {
        UserDefaults.standard.bool(forKey: "workBuddyAutoCheckin")
    }
    var refreshInterval: TimeInterval {
        let saved = UserDefaults.standard.double(forKey: "refreshInterval")
        return saved == 0 ? 10 : min(3600, max(5, saved))
    }

    private static func copyMissingFiles(from src: URL, to dst: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: src.path) else { return }
        try? fm.createDirectory(at: dst, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let enumerator = fm.enumerator(at: src, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return }
        for case let item as URL in enumerator {
            let rel = item.path.replacingOccurrences(of: src.path + "/", with: "")
            guard !rel.isEmpty, rel != item.path else { continue }
            let target = dst.appendingPathComponent(rel)
            let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                try? fm.createDirectory(at: target, withIntermediateDirectories: true)
            } else if !fm.fileExists(atPath: target.path) {
                try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.copyItem(at: item, to: target)
            }
        }
    }

    private func migrateLegacyCodexHelperIfNeeded() {
        let flagKey = "migratedFromCodexHelperV1"
        guard !featureDefaults.bool(forKey: flagKey) else { return }
        featureDefaults.set(true, forKey: flagKey)
        if let legacy = UserDefaults(suiteName: "local.codex.quota-bar") {
            let keys = [
                "refreshInterval", "codexEnabled", "geminiEnabled", "antigravityEnabled",
                "workBuddyEnabled", "usageCloudEnabled",
                "colabEnabled", "chromeCookieEnabled", "googleCookie", "colabBaselineUnits",
                QuotaProvider.defaultsKey, AntigravityStatusBarGroup.defaultsKey,
                "usageDevice", "antigravityUsageDevice", "usageDeviceID",
                "workBuddyAutoCheckin", "workBuddyLastAutoCheckins",
                CodexQuotaHistory.defaultsKey, CodexTokenPricing.feedKey
            ]
            for key in keys where featureDefaults.object(forKey: key) == nil {
                if let val = legacy.object(forKey: key) {
                    featureDefaults.set(val, forKey: key)
                }
            }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        Self.copyMissingFiles(
            from: home.appendingPathComponent("Library/Application Support/Codex Helper", isDirectory: true),
            to: home.appendingPathComponent("Library/Application Support/AI Subscription Bar", isDirectory: true)
        )
        Self.copyMissingFiles(
            from: home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/Codex Helper", isDirectory: true),
            to: home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/AI Subscription Bar", isDirectory: true)
        )
    }

    private func resetTCCIfUpdatedAndRelaunch() -> Bool {
        let appPath = Bundle.main.bundlePath
        guard appPath.hasSuffix(".app"),
              let bundleID = Bundle.main.bundleIdentifier,
              let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
              !build.isEmpty else {
            return false
        }
        let key = "lastTCCResetBuild"
        let lastBuild = featureDefaults.string(forKey: key)
        guard lastBuild != build else { return false }
        let hadPreviousInstall = lastBuild != nil || featureDefaults.bool(forKey: "migratedFromCodexHelperV1")
        featureDefaults.set(build, forKey: key)
        featureDefaults.synchronize()
        guard hadPreviousInstall else { return false }
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = [
            "-c",
            "sleep 0.5; /usr/bin/tccutil reset All \"$1\" >/dev/null 2>&1 || true; /usr/bin/open \"$2\"",
            "_",
            bundleID,
            appPath
        ]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        do {
            try helper.run()
            NSApp.terminate(nil)
            return true
        } catch {
            return false
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        migrateLegacyCodexHelperIfNeeded()
        NotificationCenter.default.addObserver(self, selector: #selector(debugLogFailed(_:)),
                                               name: ProxyDebugLog.failureNotification, object: nil)
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
            NSApp.terminate(nil)
            return
        }
        if resetTCCIfUpdatedAndRelaunch() { return }
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.cell?.wraps = true
        status.button?.cell?.usesSingleLineMode = false
        applyProxyRouteState()
        refreshAll()
        resetTimer()
        resetBackgroundTimer()
        resetWorkBuddyTimer()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refreshAll), name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(workBuddyWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        backgroundTimer?.invalidate()
        workBuddyTimer?.invalidate()
        workBuddyProxy.stop()
    }

    // 路由开关与 listener 生命周期绑定。
    func applyProxyRouteState() {
        try? workBuddyProxy.setWorkBuddyRunning(workBuddyRouteAvailable)
    }

    func resetTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(timeInterval: refreshInterval, target: self, selector: #selector(refreshAll), userInfo: nil, repeats: true)
    }

    func resetBackgroundTimer() {
        backgroundTimer?.invalidate()
        backgroundTimer = Timer.scheduledTimer(timeInterval: inactiveBackgroundInterval, target: self, selector: #selector(refreshInactiveProviders), userInfo: nil, repeats: true)
    }

    @objc func refreshInactiveProviders() {
        let now = Date()
        for provider in availableProviders where provider != activeProvider && provider != .workBuddy {
            if let last = lastProviderRefresh[provider], now.timeIntervalSince(last) < inactiveBackgroundInterval {
                continue
            }
            switch provider {
            case .codex: refresh()
            case .gemini:
                refreshGemini()
                refreshFlow()
                refreshFlowMusic()
            case .antigravity:
                refreshAntigravity()
                if colabEnabled {
                    let shouldRefreshColab = lastProviderRefresh[.colab].map { now.timeIntervalSince($0) >= inactiveBackgroundInterval } ?? true
                    if shouldRefreshColab { refreshColab() }
                }
            case .colab, .workBuddy: break
            }
        }
    }

    private func isQuotaStale(_ date: Date?) -> Bool {
        guard let date else { return true }
        return Date().timeIntervalSince(date) > max(30, refreshInterval * 3)
    }

    private func isExtendedQuotaStale(_ date: Date?) -> Bool {
        guard let date else { return true }
        return Date().timeIntervalSince(date) > max(60, refreshInterval * 6)
    }

    private func activeProviderHasEmptyData() -> Bool {
        switch activeProvider {
        case .codex: return quota == nil
        case .gemini: return geminiQuota == nil || (flowQuota == nil && flowError == nil) || (flowMusicQuota == nil && flowMusicError == nil)
        case .antigravity: return antigravityQuota == nil || (colabEnabled && colabQuota == nil && colabError == nil)
        case .colab: return colabQuota == nil
        case .workBuddy: return workBuddyState == nil
        }
    }

    @objc func refreshAll() {
        switch activeProvider {
        case .codex: if codexEnabled { refresh() }
        case .gemini:
            if geminiEnabled {
                refreshGemini()
                if flowQuota == nil || isExtendedQuotaStale(flowUpdated) { refreshFlow() }
                if flowMusicQuota == nil || isExtendedQuotaStale(flowMusicUpdated) { refreshFlowMusic() }
            }
        case .antigravity:
            if antigravityEnabled {
                refreshAntigravity()
                if colabEnabled, colabQuota == nil || isExtendedQuotaStale(colabUpdated) { refreshColab() }
            }
        case .colab: break
        case .workBuddy: if workBuddyEnabled { refreshWorkBuddy(autoClaim: true) }
        }
        if activeProvider != .workBuddy, workBuddyEnabled {
            let shouldBackgroundRefresh = lastWorkBuddyBackgroundRefresh.map {
                Date().timeIntervalSince($0) >= workBuddyBackgroundInterval
            } ?? true
            if shouldBackgroundRefresh { refreshWorkBuddy(autoClaim: true) }
        }
        refreshInactiveProviders()
    }

    @objc func refreshCurrentProviderNow() {
        switch activeProvider {
        case .codex:
            if codexEnabled { refresh() }
        case .gemini:
            if geminiEnabled {
                refreshGemini()
                refreshFlow()
                refreshFlowMusic()
            }
        case .antigravity:
            if antigravityEnabled {
                refreshAntigravity()
                if colabEnabled { refreshColab() }
            }
        case .colab: break
        case .workBuddy:
            if workBuddyEnabled { refreshWorkBuddy(autoClaim: true, forceRefreshModels: true) }
        }
    }

    @objc func selectProviderSegment(_ sender: AnyObject) {
        let providers = availableProviders
        let index: Int
        if let tabBar = sender as? GlassTabBar { index = tabBar.selectedSegment }
        else if let seg = sender as? NSSegmentedControl { index = seg.selectedSegment }
        else { return }
        guard index >= 0, index < providers.count else { return }
        selectProvider(providers[index])
    }

    func selectProvider(_ provider: QuotaProvider) {
        let available = availableProviders
        let target = available.contains(provider) ? provider : (available.first ?? .codex)
        guard activeProvider != target else { return }
        activeProvider = target
        updateStatusBar()
        switch target {
        case .codex:
            if codexEnabled {
                if quota == nil || error != nil { refresh() }
                else if tokenUsage == nil || tokenUsageError != nil { refreshTokenUsage() }
            }
        case .gemini:
            if geminiEnabled {
                if geminiQuota == nil || geminiError != nil { refreshGemini() }
                if flowQuota == nil || flowError != nil { refreshFlow() }
                if flowMusicQuota == nil || flowMusicError != nil { refreshFlowMusic() }
            }
        case .antigravity:
            if antigravityEnabled {
                if antigravityQuota == nil || antigravityError != nil {
                    refreshAntigravity()
                } else if antigravityTokenUsage == nil || antigravityTokenUsageError != nil || isQuotaStale(antigravityUpdated) {
                    refreshAntigravityTokenUsage()
                }
                if colabEnabled, colabQuota == nil || colabError != nil { refreshColab() }
            }
        case .colab: break
        case .workBuddy:
            if workBuddyEnabled, workBuddyState == nil || workBuddyError != nil { refreshWorkBuddy(autoClaim: true) }
        }
        if menuTracking, let menu = status?.menu {
            allowLiveMenuUpdate = activeProviderHasEmptyData()
            DispatchQueue.main.async {
                self.populateMenu(menu, keepFirstItem: true)
                menu.update()
            }
        } else {
            render()
        }
    }

    @objc func openGeminiUsagePage() {
        if let url = URL(string: GeminiQuotaReader.usagePageURL) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func openFlowPage() {
        if let url = URL(string: FlowQuotaReader.pageURL) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func openFlowMusicPage() {
        if let url = URL(string: "https://www.flowmusic.app/session") {
            NSWorkspace.shared.open(url)
        }
    }



    @objc func toggleAntigravitySessionInspectorPlugin() {
        do {
            if AntigravitySessionInspectorPlugin.isInstalled() {
                try AntigravitySessionInspectorPlugin.uninstall()
            } else {
                try AntigravitySessionInspectorPlugin.install()
            }
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Session Inspector 插件操作失败"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
        render()
    }

    private func dashboardInputs() -> (codex: UsageDashboard.ProviderInput, antigravity: UsageDashboard.ProviderInput) {
        let codex = UsageDashboard.ProviderInput(
            id: "codex",
            name: "Codex",
            quota: quota,
            quotaUpdated: updated,
            snapshot: tokenUsage,
            selectedDeviceID: usageDevice,
            cloudEnabled: usageCloudEnabled,
            error: tokenUsageError ?? error
        )
        let antigravity = UsageDashboard.ProviderInput(
            id: "antigravity",
            name: "Antigravity",
            quota: antigravityQuota,
            quotaUpdated: antigravityUpdated,
            snapshot: antigravityTokenUsage,
            selectedDeviceID: antigravityUsageDevice,
            cloudEnabled: usageCloudEnabled,
            error: antigravityTokenUsageError ?? antigravityError
        )
        return (codex, antigravity)
    }

    @objc func openUsageDashboard() {
        let activeID = activeProvider == .antigravity ? "antigravity" : "codex"
        let inputs = dashboardInputs()
        UsageDashboard.open(activeProviderID: activeID, codex: inputs.codex, antigravity: inputs.antigravity)
        if codexEnabled {
            if quota == nil { refresh() } else if tokenUsage == nil { refreshTokenUsage() }
        }
        if antigravityEnabled {
            if antigravityQuota == nil { refreshAntigravity() } else if antigravityTokenUsage == nil { refreshAntigravityTokenUsage() }
        }
    }

    private func syncUsageDashboardIfActive() {
        let activeID = activeProvider == .antigravity ? "antigravity" : "codex"
        let inputs = dashboardInputs()
        UsageDashboard.syncIfActive(activeProviderID: activeID, codex: inputs.codex, antigravity: inputs.antigravity)
    }

    @objc func refreshGemini() {
        guard !geminiRefreshing else { return }
        lastProviderRefresh[.gemini] = Date()
        geminiRefreshing = true
        if activeProvider == .gemini {
            if !menuTracking { render() } else { updateStatusBar() }
        }
        let cookie = googleCookie
        let useChrome = chromeCookieEnabled
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try GeminiQuotaReader.readQuota(cookieHeader: cookie, allowChromeCookies: useChrome) }
            DispatchQueue.main.async {
                self.geminiRefreshing = false
                switch result {
                case .success(let value):
                    self.geminiQuota = value
                    self.geminiUpdated = Date()
                    self.geminiError = nil
                case .failure(let failure):
                    self.geminiError = failure.localizedDescription
                }
                if self.activeProvider == .gemini { self.render() }
            }
        }
    }

    @objc func refreshFlow() {
        guard geminiEnabled, !flowRefreshing else { return }
        flowRefreshing = true
        if activeProvider == .gemini {
            if !menuTracking { render() } else { updateStatusBar() }
        }
        let cookie = googleCookie
        let useChrome = chromeCookieEnabled
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try FlowQuotaReader.readQuota(cookieHeader: cookie, allowChromeCookies: useChrome) }
            DispatchQueue.main.async {
                self.flowRefreshing = false
                switch result {
                case .success(let value):
                    self.flowQuota = value
                    self.flowUpdated = Date()
                    self.flowError = nil
                case .failure(let failure):
                    self.flowError = failure.localizedDescription
                }
                if self.activeProvider == .gemini { self.render() }
            }
        }
    }

    @objc func refreshFlowMusic() {
        guard geminiEnabled, !flowMusicRefreshing else { return }
        flowMusicRefreshing = true
        if activeProvider == .gemini {
            if !menuTracking { render() } else { updateStatusBar() }
        }
        let useChrome = chromeCookieEnabled
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try FlowMusicQuotaReader.readQuota(allowChromeCookies: useChrome) }
            DispatchQueue.main.async {
                self.flowMusicRefreshing = false
                switch result {
                case .success(let value):
                    self.flowMusicQuota = value
                    self.flowMusicUpdated = Date()
                    self.flowMusicError = nil
                case .failure(let failure):
                    self.flowMusicError = failure.localizedDescription
                }
                if self.activeProvider == .gemini { self.render() }
            }
        }
    }



    @objc func refreshAntigravity() {
        refreshAntigravityTokenUsage()
        guard !antigravityRefreshing else { return }
        lastProviderRefresh[.antigravity] = Date()
        antigravityRefreshing = true
        if activeProvider == .antigravity {
            if !menuTracking { render() } else { updateStatusBar() }
        }
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try AntigravityQuotaReader.readQuota() }
            DispatchQueue.main.async {
                self.antigravityRefreshing = false
                switch result {
                case .success(let value):
                    self.antigravityQuota = value
                    self.antigravityUpdated = Date()
                    self.antigravityError = nil
                    self.refreshAntigravityTokenUsage()
                case .failure(let failure):
                    self.antigravityError = failure.localizedDescription
                }
                if self.activeProvider == .antigravity { self.render() }
            }
        }
    }

    private func refreshAntigravityTokenUsage() {
        guard !antigravityTokenUsageBusy else { return }
        antigravityTokenUsageBusy = true
        let requestedRange = antigravityTokenUsageRange
        let requestedWeek = antigravityQuota?.weeklyRange()
        let requestedCloud = usageCloudEnabled
        let requestedDevice = antigravityUsageDevice
        antigravityUsageQueue.async {
            let result = Result {
                try self.antigravityUsageReader.read(
                    weeklyRange: requestedWeek,
                    range: requestedRange,
                    sync: requestedCloud ? self.antigravityUsageSync : nil,
                    device: requestedDevice
                )
            }
            DispatchQueue.main.async {
                self.antigravityTokenUsageBusy = false
                guard self.antigravityTokenUsageRange == requestedRange,
                      self.antigravityQuota?.weeklyRange() == requestedWeek,
                      self.usageCloudEnabled == requestedCloud,
                      self.antigravityUsageDevice == requestedDevice else {
                    self.refreshAntigravityTokenUsage()
                    return
                }
                switch result {
                case .success(let value):
                    self.antigravityTokenUsage = value
                    self.antigravityTokenUsageError = nil
                case .failure(let error):
                    self.antigravityTokenUsageError = error.localizedDescription
                }
                self.syncUsageDashboardIfActive()
                if self.activeProvider == .antigravity { self.render() }
            }
        }
    }

    @objc func refreshColab() {
        guard colabEnabled, !colabRefreshing else { return }
        lastProviderRefresh[.colab] = Date()
        colabRefreshing = true
        if activeProvider == .antigravity {
            if !menuTracking { render() } else { updateStatusBar() }
        }
        let cookie = googleCookie
        let baseline = colabBaselineUnits
        let useChrome = chromeCookieEnabled
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try ColabQuotaReader.readQuota(cookieHeader: cookie, baselineUnits: baseline, allowChromeCookies: useChrome) }
            DispatchQueue.main.async {
                self.colabRefreshing = false
                switch result {
                case .success(let value):
                    self.colabQuota = value
                    self.colabUpdated = Date()
                    self.colabError = nil
                case .failure(let failure):
                    self.colabError = failure.localizedDescription
                }
                if self.activeProvider == .antigravity { self.render() }
            }
        }
    }

    func resetWorkBuddyTimer() {
        workBuddyTimer?.invalidate()
        workBuddyTimer = nil
        guard workBuddyEnabled, autoCheckin else { return }
        guard let next = Calendar.current.nextDate(after: Date(), matching: DateComponents(hour: 0, minute: 5), matchingPolicy: .nextTime) else { return }
        workBuddyTimer = Timer(fireAt: next, interval: 0, target: self, selector: #selector(scheduledWorkBuddyCheckin), userInfo: nil, repeats: false)
        RunLoop.main.add(workBuddyTimer!, forMode: .common)
    }

    @objc func scheduledWorkBuddyCheckin() {
        refreshWorkBuddy(autoClaim: true)
        resetWorkBuddyTimer()
    }

    @objc func workBuddyWake() {
        refreshWorkBuddy(autoClaim: true)
        resetWorkBuddyTimer()
    }

    @objc func refresh() {
        refreshTokenUsage()
        guard !refreshing else { return }
        lastProviderRefresh[.codex] = Date()
        refreshing = true
        if activeProvider == .codex {
            if !menuTracking { render() } else { updateStatusBar() }
        }
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try readQuota() }
            DispatchQueue.main.async {
                self.refreshing = false
                switch result {
                case .success(let value):
                    self.quota = value
                    self.updated = Date()
                    self.error = nil
                    self.refreshTokenUsage()
                case .failure(let failure):
                    self.error = (failure as? QueryError)?.rawValue ?? QueryError.response.rawValue
                }
                if self.activeProvider == .codex { self.render() }
            }
        }
    }

    private func refreshTokenUsage() {
        guard !tokenUsageBusy else { return }
        tokenUsageBusy = true
        let requestedRange = tokenUsageRange
        let requestedWeek = quota?.weeklyRange()
        let requestedQuota = quota
        let requestedQuotaTime = updated
        let historyData = featureDefaults.data(forKey: CodexQuotaHistory.defaultsKey)
        let requestedCloud = usageCloudEnabled
        let requestedDevice = usageDevice
        let requestedPricing = UserDefaults.standard.data(forKey: CodexTokenPricing.feedKey)
        tokenUsageQueue.async {
            let result = Result { try readTokenUsage(self.tokenUsageReader, quota: requestedQuota,
                quotaObservedAt: requestedQuotaTime, historyData: historyData, range: requestedRange,
                sync: requestedCloud ? self.usageSync : nil, device: requestedDevice) }
            DispatchQueue.main.async {
                self.tokenUsageBusy = false
                guard self.tokenUsageRange == requestedRange, self.quota?.weeklyRange() == requestedWeek,
                      self.usageCloudEnabled == requestedCloud, self.usageDevice == requestedDevice,
                      UserDefaults.standard.data(forKey: CodexTokenPricing.feedKey) == requestedPricing else {
                    self.refreshTokenUsage()
                    return
                }
                switch result {
                case .success(let value):
                    self.tokenUsage = value.snapshot
                    if let data = value.historyData { self.featureDefaults.set(data, forKey: CodexQuotaHistory.defaultsKey) }
                    self.tokenUsageError = nil
                case .failure(let error):
                    self.tokenUsageError = error.localizedDescription
                }
                self.syncUsageDashboardIfActive()
                if self.activeProvider == .codex { self.render() }
            }
        }
    }

    private func activeQuotaState() -> (quota: Quota?, updated: Date?, error: String?, refreshing: Bool) {
        switch activeProvider {
        case .codex: return (quota, updated, error, refreshing)
        case .gemini: return (geminiQuota, geminiUpdated, geminiError, geminiRefreshing)
        case .antigravity: return (antigravityQuota, antigravityUpdated, antigravityError, antigravityRefreshing)
        case .colab: return (nil, colabUpdated, colabError, colabRefreshing)
        case .workBuddy: return (nil, workBuddyUpdated, workBuddyError, workBuddyBusy)
        }
    }

    func updateStatusBar() {
        guard status != nil else { return }
        let title: String
        let toolTip: String
        let accessibility: String
        if activeProvider == .workBuddy {
            let stale = workBuddyError != nil
            let body: String
            if let remaining = workBuddyState?.remaining {
                let formatted = remaining.formatted(.number.precision(.fractionLength(0...1)))
                body = "credits\n\(formatted)"
                accessibility = "WorkBuddy 剩余积分 \(formatted)"
            } else {
                body = workBuddyBusy ? "正在\n读取" : "积分\n不可用"
                accessibility = "WorkBuddy 剩余积分暂不可用"
            }
            title = (stale ? "⚠ " : "") + body
            toolTip = "WorkBuddy 剩余积分" + (stale ? "（上次数据，尚未更新）" : "")
        } else {
            let state = activeQuotaState()
            let stale = state.error != nil || (state.updated.map { Date().timeIntervalSince($0) > max(30, refreshInterval * 3) } ?? false)
            let barBody: String
            if let activeQuota = state.quota {
                switch activeProvider {
                case .codex: barBody = activeQuota.statusBarTitle
                case .antigravity: barBody = activeQuota.antigravityStatusBarTitle(for: .gemini)
                default: barBody = activeQuota.constrainedStatusBarTitle
                }
            } else {
                barBody = state.refreshing ? "正在\n读取" : "额度\n不可用"
            }
            title = (stale ? "⚠ " : "") + barBody
            let name = activeProvider.displayName
            toolTip = "\(name) 剩余额度 · 点击查看重置时间" + (stale ? "（上次数据，尚未更新）" : "")
            accessibility = "\(name) 剩余额度 " + (state.quota?.title ?? "暂不可用")
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.minimumLineHeight = 10
        paragraph.maximumLineHeight = 10
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .bold),
            .baselineOffset: -5,
            .paragraphStyle: paragraph
        ]
        let icon = providerStatusBarIcon(for: activeProvider)
        let textWidth = ceil(title.components(separatedBy: "\n").map { ($0 as NSString).size(withAttributes: attributes).width }.max() ?? 24)
        status.length = textWidth + icon.size.width + 10
        status.button?.image = icon
        status.button?.imagePosition = .imageLeft
        status.button?.imageHugsTitle = true
        status.button?.alignment = .center
        status.button?.attributedTitle = NSAttributedString(string: title, attributes: attributes)
        status.button?.toolTip = toolTip
        status.button?.setAccessibilityLabel(accessibility)
    }

    func render() {
        updateStatusBar()
        if menuTracking {
            if allowLiveMenuUpdate, let menu = status?.menu {
                populateMenu(menu, keepFirstItem: true)
                menu.update()
                if !activeProviderHasEmptyData() { allowLiveMenuUpdate = false }
            }
            return
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        menu.minimumWidth = 320
        populateMenu(menu, keepFirstItem: false)
        status.menu = menu
    }

    private func populateMenu(_ menu: NSMenu, keepFirstItem: Bool) {
        menu.minimumWidth = 320
        if keepFirstItem {
            while menu.items.count > 1 { menu.removeItem(at: menu.items.count - 1) }
        } else {
            menu.removeAllItems()
            let switcherItem = NSMenuItem()
            switcherItem.view = providerSwitcherView(selected: activeProvider, providers: availableProviders, target: self, action: #selector(selectProviderSegment(_:)))
            menu.addItem(switcherItem)
        }
        let state = activeQuotaState()
        let stale = state.error != nil || (state.updated.map { Date().timeIntervalSince($0) > max(30, refreshInterval * 3) } ?? false)
        @discardableResult func section(_ title: String) -> NSMenuItem {
            let item = NSMenuItem.sectionHeader(title: title)
            menu.addItem(item)
            return item
        }
        @discardableResult func info(_ text: String, in destination: NSMenu? = nil) -> NSMenuItem {
            let item = NSMenuItem()
            item.view = menuInfo(text)
            item.isEnabled = false
            (destination ?? menu).addItem(item)
            return item
        }
        @discardableResult func mutedLine(_ text: String, in destination: NSMenu? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            item.attributedTitle = NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.secondaryLabelColor
            ])
            item.isEnabled = false
            (destination ?? menu).addItem(item)
            return item
        }
        func alignedPeriodTitle(_ name: String, amount: String) -> NSAttributedString {
            let p = NSMutableParagraphStyle()
            p.tabStops = [NSTextTab(textAlignment: .right, location: 238, options: [:])]
            let str = NSMutableAttributedString(string: "\(name)\t\(amount)", attributes: [
                .font: NSFont.menuFont(ofSize: 13),
                .paragraphStyle: p
            ])
            let amountLen = (amount as NSString).length
            str.addAttribute(.font, value: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
                             range: NSRange(location: str.length - amountLen, length: amountLen))
            return str
        }
        func rightCheckTitle(_ text: String, checked: Bool) -> NSAttributedString {
            let p = NSMutableParagraphStyle()
            p.tabStops = [NSTextTab(textAlignment: .right, location: 238, options: [:])]
            let full = checked ? "\(text)\t✓" : text
            let str = NSMutableAttributedString(string: full, attributes: [
                .font: NSFont.menuFont(ofSize: 13),
                .paragraphStyle: p
            ])
            if checked {
                str.addAttributes([
                    .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                    .foregroundColor: NSColor.controlAccentColor
                ], range: NSRange(location: str.length - 1, length: 1))
            }
            return str
        }
        func installPrompt(_ title: String, copyText: String) {
            let item = NSMenuItem(title: title, action: #selector(copyInstallInstruction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = copyText
            item.toolTip = "点击复制：\(copyText)"
            item.isEnabled = true
            menu.addItem(item)
        }
        func modelProbeItem(service: String, id: String, title: String, canMeasure: Bool = true) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let button = ModelProbeButton(service: service, modelID: id, title: title, canMeasure: canMeasure)
            button.target = self
            button.action = #selector(measureModel(_:))
            button.show(modelLatencies["\(service):\(id)"])
            let row = NSView(frame: NSRect(x: 0, y: 0, width: button.frame.width + 32, height: 24))
            button.frame.origin.x = 16
            row.addSubview(button)
            item.view = row
            return item
        }
        func addColabSection() {
            guard colabEnabled else { return }
            let colabStale = colabError != nil || (colabUpdated.map { Date().timeIntervalSince($0) > max(60, refreshInterval * 6) } ?? false)
            let heading = NSMenuItem()
            heading.view = quotaHeading("Google Colab", plan: colabQuota?.subscriptionTier)
            menu.addItem(heading)
            if let colabQuota {
                let cardItem = NSMenuItem()
                cardItem.view = colabQuotaRow(colabQuota, stale: colabStale)
                menu.addItem(cardItem)
                if let colabError { info("⚠ " + colabError) }
            } else if let colabError {
                info("⚠ " + colabError)
                installPrompt("点击复制 Colab CLI 安装命令", copyText: ColabQuotaReader.installCommand)
            } else {
                info(colabRefreshing ? "正在读取 Colab 算力余额…" : "暂无 Colab 算力数据")
            }
            menu.addItem(.separator())
        }
        func addFlowSections() {
            let flowStale = flowError != nil || (flowUpdated.map { Date().timeIntervalSince($0) > max(60, refreshInterval * 6) } ?? false)
            let flowHeading = NSMenuItem()
            flowHeading.view = quotaHeading("Google Flow", plan: flowQuota?.subscriptionTier)
            menu.addItem(flowHeading)
            if let flowQuota {
                let cardItem = NSMenuItem()
                cardItem.view = flowQuotaRow(flowQuota, stale: flowStale)
                menu.addItem(cardItem)
                if let flowError { info("⚠ " + flowError) }
            } else if let flowError {
                info("⚠ " + flowError)
            } else {
                info(flowRefreshing ? "正在读取 Flow 积分…" : "暂无 Flow 积分数据")
            }
            menu.addItem(.separator())

            let musicStale = flowMusicError != nil || (flowMusicUpdated.map { Date().timeIntervalSince($0) > max(60, refreshInterval * 6) } ?? false)
            let musicHeading = NSMenuItem()
            musicHeading.view = quotaHeading("Flow Music", plan: flowMusicQuota?.subscriptionTier)
            menu.addItem(musicHeading)
            if let flowMusicQuota {
                let cardItem = NSMenuItem()
                cardItem.view = flowMusicQuotaRow(flowMusicQuota, stale: musicStale)
                menu.addItem(cardItem)
                if let flowMusicError { info("⚠ " + flowMusicError) }
            } else if let flowMusicError {
                info("⚠ " + flowMusicError)
            } else {
                info(flowMusicRefreshing ? "正在读取 Flow Music 积分…" : "暂无 Flow Music 积分数据")
            }
            menu.addItem(.separator())
        }

        let codexInstalled = codexExecutable() != nil
        let workBuddyInstalled = workBuddyEnabled && workBuddyCLIInstalled
        if activeProvider == .codex {
            if !codexInstalled {
                installPrompt("⚠ 未检测到 Codex CLI，点击复制安装命令", copyText: codexInstallCommand)
                menu.addItem(.separator())
            }
        } else if activeProvider == .antigravity, AntigravityQuotaReader.agyExecutable() == nil, antigravityQuota == nil {
            installPrompt("⚠ 未检测到 agy CLI，点击复制安装命令", copyText: AntigravityQuotaReader.installCommand)
            menu.addItem(.separator())
        } else if activeProvider == .workBuddy, !workBuddyInstalled {
            installPrompt("⚠ 未检测到 WorkBuddy CLI，点击复制官网地址", copyText: workBuddyInstallURL)
            menu.addItem(.separator())
        }
        if activeProvider != .workBuddy {
            if let currentQuota = state.quota, !currentQuota.buckets.isEmpty {
                for (id, bucket) in currentQuota.buckets {
                    let bucketKey = (id + " " + (bucket.limitName ?? "")).lowercased()
                    let isAntigravityClaude = activeProvider == .antigravity
                        && (bucketKey.contains("claude") || bucketKey.contains("gpt") || bucketKey.contains("3p"))
                    if isAntigravityClaude {
                        if !bucket.windows.isEmpty {
                            let item = NSMenuItem()
                            item.view = claudeRingQuotaRow(bucket.windows, stale: stale)
                            menu.addItem(item)
                        }
                        continue
                    }
                    let fallbackName = activeProvider == .codex && id == "codex" ? "Codex" : (bucket.limitName ?? activeProvider.displayName)
                    let name = bucket.limitName ?? fallbackName
                    let heading = NSMenuItem()
                    heading.view = quotaHeading(name, plan: bucket.planType)
                    menu.addItem(heading)
                    if bucket.windows.isEmpty { info("此账户暂无额度窗口数据") }
                    for window in bucket.windows {
                        let item = NSMenuItem()
                        item.view = quotaRow(window, stale: stale)
                        menu.addItem(item)
                    }
                }
            } else if state.error == nil {
                info(state.refreshing ? "正在读取 \(activeProvider.displayName) 额度…" : "当前账户暂无额度数据")
            }
            menu.addItem(.separator())
            if let activeError = state.error { info("⚠ " + activeError) }
            if stale, state.quota != nil { info("显示上次结果，请刷新后确认") }
            if activeProvider == .gemini {
                addFlowSections()
                if geminiError != nil || flowError != nil {
                    let configCookie = NSMenuItem(title: "配置 Google Cookie…", action: #selector(showSettings), keyEquivalent: "")
                    configCookie.target = self
                    menu.addItem(configCookie)
                }
                let openPage = NSMenuItem(title: "打开 Gemini 用量页", action: #selector(openGeminiUsagePage), keyEquivalent: "")
                openPage.target = self
                menu.addItem(openPage)
                let openFlow = NSMenuItem(title: "打开 Google Flow", action: #selector(openFlowPage), keyEquivalent: "")
                openFlow.target = self
                menu.addItem(openFlow)
                let openFlowMusic = NSMenuItem(title: "打开 Flow Music", action: #selector(openFlowMusicPage), keyEquivalent: "")
                openFlowMusic.target = self
                menu.addItem(openFlowMusic)
                menu.addItem(.separator())
            } else if state.error != nil || (stale && state.quota != nil) {
                menu.addItem(.separator())
            }
        }
    if activeProvider == .antigravity {
        addColabSection()
        let injectInspector = NSMenuItem(title: "Inject Session Inspector Plugin", action: #selector(toggleAntigravitySessionInspectorPlugin), keyEquivalent: "")
        injectInspector.target = self
        injectInspector.attributedTitle = rightCheckTitle("Inject Session Inspector Plugin", checked: AntigravitySessionInspectorPlugin.isInstalled())
        menu.addItem(injectInspector)
        menu.addItem(.separator())
        section("费用估算 · USD")
        var addedAgyDashboard = false
        func addAgyDashboardItem() {
            guard !addedAgyDashboard else { return }
            addedAgyDashboard = true
            let panel = NSMenuItem(title: "额度面板…", action: #selector(openUsageDashboard), keyEquivalent: "")
            panel.target = self
            menu.addItem(panel)
        }
        if let agyUsage = antigravityTokenUsage {
            if usageCloudEnabled {
                let name = antigravityUsageDevice.flatMap { id in agyUsage.devices.first { $0.id == id }?.name } ?? (antigravityUsageDevice == nil ? "全部设备" : "设备暂不可用")
                let scope = NSMenuItem(title: "统计来源：\(name)", action: nil, keyEquivalent: "")
                let choices = NSMenu()
                let all = NSMenuItem(title: "全部设备（去重合并）", action: #selector(selectAntigravityUsageDevice(_:)), keyEquivalent: "")
                all.target = self
                all.state = antigravityUsageDevice == nil ? .on : .off
                choices.addItem(all)
                for device in agyUsage.devices {
                    let item = NSMenuItem(title: device.name + (device.id == antigravityUsageSync.deviceID ? "（本机）" : ""),
                                          action: #selector(selectAntigravityUsageDevice(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = device.id
                    item.state = antigravityUsageDevice == device.id ? .on : .off
                    choices.addItem(item)
                    info(device.updated.map { "数据更新于 " + $0.formatted(date: .numeric, time: .standard) } ?? "暂无已同步记录", in: choices)
                }
                scope.submenu = choices
                menu.addItem(scope)
            }
            for period in agyUsage.periods {
                if period.name == "当前周额度", period.interval != antigravityQuota?.weeklyRange() { continue }
                guard CodexTokenPricing.dollars(period.estimatedUSD) != "$0.00" else { continue }
                let amount = CodexTokenPricing.dollars(period.estimatedUSD)
                let item = NSMenuItem(title: "\(period.name) · \(amount)", action: nil, keyEquivalent: "")
                item.attributedTitle = alignedPeriodTitle(period.name, amount: amount)
                let periodMenu = NSMenu()
                periodMenu.autoenablesItems = false
                for (group, amounts) in period.models.sorted(by: {
                    let left = period.costs[$0.key]?.total ?? 0, right = period.costs[$1.key]?.total ?? 0
                    return left == right ? $0.key.model < $1.key.model : left > right
                }) {
                    let costs = period.costs[group] ?? CodexTokenCosts()
                    let price = CodexTokenPricing.dollars(costs.total)
                    let performance = period.performance[group] ?? CodexOutputPerformance()
                    let modelItem = NSMenuItem(title: "\(group.model) · \(price) · \(performance.label)", action: nil, keyEquivalent: "")
                    let details = NSMenu()
                    details.autoenablesItems = false
                    for text in [performance.label, performance.sampleLabel] + costs.rows(amounts: amounts) + ["缓存已计入输入", "推理已计入输出"] {
                        let row = NSMenuItem(title: text, action: nil, keyEquivalent: "")
                        row.isEnabled = false
                        details.addItem(row)
                    }
                    modelItem.submenu = details
                    periodMenu.addItem(modelItem)
                }
                if periodMenu.items.isEmpty {
                    let empty = NSMenuItem(title: "暂无可展示的计价模型", action: nil, keyEquivalent: "")
                    empty.isEnabled = false
                    periodMenu.addItem(empty)
                }
                item.submenu = periodMenu
                periodMenu.addItem(.separator())
                var intervalText = "\(period.interval.start.formatted(date: .numeric, time: .shortened)) 至 \(period.interval.end.formatted(date: .numeric, time: .shortened))\n时区：\(agyUsage.timeZone)"
                if period.isDateQuery, let range = antigravityTokenUsageRange {
                    let end = range.end.addingTimeInterval(-1)
                    intervalText = "\(range.start.formatted(date: .numeric, time: .omitted)) 至 \(end.formatted(date: .numeric, time: .omitted))（含首尾当天）\n时区：\(agyUsage.timeZone)"
                }
                info(intervalText, in: periodMenu)
                menu.addItem(item)
                if period.name == "当前周额度" { addAgyDashboardItem() }
            }
            if agyUsage.periods.allSatisfy({ CodexTokenPricing.dollars($0.estimatedUSD) == "$0.00" }) { mutedLine("暂无可展示的计价用量") }
            addAgyDashboardItem()
            mutedLine("更新于 \(agyUsage.updated.formatted(date: .omitted, time: .standard))")
        } else if antigravityTokenUsageError == nil {
            mutedLine(antigravityTokenUsageBusy ? "正在计算本地用量…" : "暂无本地用量数据")
        }
        let dateQuery = NSMenuItem(title: "按日期区间查询…", action: #selector(showTokenDateRange), keyEquivalent: "")
        dateQuery.target = self
        menu.addItem(dateQuery)
        if antigravityTokenUsageRange != nil {
            let clearQuery = NSMenuItem(title: "清除日期查询", action: #selector(clearTokenDateRange), keyEquivalent: "")
            clearQuery.target = self
            menu.addItem(clearQuery)
        }
        menu.addItem(.separator())
    }
    if activeProvider == .codex {
        section("费用估算 · USD")
        var addedCodexDashboard = false
        func addCodexDashboardItem() {
            guard !addedCodexDashboard else { return }
            addedCodexDashboard = true
            let panel = NSMenuItem(title: "额度面板…", action: #selector(openUsageDashboard), keyEquivalent: "")
            panel.target = self
            menu.addItem(panel)
        }
        if let tokenUsage {
            if usageCloudEnabled {
                let name = usageDevice.flatMap { id in tokenUsage.devices.first { $0.id == id }?.name } ?? (usageDevice == nil ? "全部设备" : "设备暂不可用")
                let scope = NSMenuItem(title: "统计来源：\(name)", action: nil, keyEquivalent: "")
                let choices = NSMenu()
                let all = NSMenuItem(title: "全部设备（去重合并）", action: #selector(selectUsageDevice(_:)), keyEquivalent: "")
                all.target = self
                all.state = usageDevice == nil ? .on : .off
                choices.addItem(all)
                for device in tokenUsage.devices {
                    let item = NSMenuItem(title: device.name + (device.id == usageSync.deviceID ? "（本机）" : ""),
                                          action: #selector(selectUsageDevice(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = device.id
                    item.state = usageDevice == device.id ? .on : .off
                    choices.addItem(item)
                    info(device.updated.map { "数据更新于 " + $0.formatted(date: .numeric, time: .standard) } ?? "暂无已同步记录", in: choices)
                }
                scope.submenu = choices
                menu.addItem(scope)
            }
            for period in tokenUsage.periods {
                if period.name == "当前周额度", period.interval != quota?.weeklyRange() { continue }
                guard CodexTokenPricing.dollars(period.estimatedUSD) != "$0.00" else { continue }
                let amount = CodexTokenPricing.dollars(period.estimatedUSD)
                let item = NSMenuItem(title: "\(period.name) · \(amount)", action: nil, keyEquivalent: "")
                item.attributedTitle = alignedPeriodTitle(period.name, amount: amount)
                let periodMenu = NSMenu()
                periodMenu.autoenablesItems = false
                for (group, amounts) in period.models.sorted(by: {
                    let left = period.costs[$0.key]?.total ?? 0, right = period.costs[$1.key]?.total ?? 0
                    return left == right ? $0.key.title < $1.key.title : left > right
                }) {
                    let costs = period.costs[group] ?? CodexTokenCosts()
                    let price = CodexTokenPricing.dollars(costs.total)
                    guard price != "$0.00" else { continue }
                    let performance = period.performance[group] ?? CodexOutputPerformance()
                    let modelItem = NSMenuItem(title: "\(group.title) · \(price) · \(performance.label)", action: nil, keyEquivalent: "")
                    let details = NSMenu()
                    details.autoenablesItems = false
                    for text in [performance.label, performance.sampleLabel] + costs.rows(amounts: amounts) + ["缓存已计入输入", "推理已计入输出"] {
                        let row = NSMenuItem(title: text, action: nil, keyEquivalent: "")
                        row.isEnabled = false
                        details.addItem(row)
                    }
                    modelItem.submenu = details
                    periodMenu.addItem(modelItem)
                }
                if periodMenu.items.isEmpty {
                    let empty = NSMenuItem(title: "暂无可展示的计价模型", action: nil, keyEquivalent: "")
                    empty.isEnabled = false
                    periodMenu.addItem(empty)
                }
                item.submenu = periodMenu
                periodMenu.addItem(.separator())
                var intervalText = "\(period.interval.start.formatted(date: .numeric, time: .shortened)) 至 \(period.interval.end.formatted(date: .numeric, time: .shortened))\n时区：\(tokenUsage.timeZone)"
                if period.isDateQuery, let range = tokenUsageRange {
                    let end = range.end.addingTimeInterval(-1)
                    intervalText = "\(range.start.formatted(date: .numeric, time: .omitted)) 至 \(end.formatted(date: .numeric, time: .omitted))（含首尾当天）\n时区：\(tokenUsage.timeZone)"
                }
                info(intervalText, in: periodMenu)
                if period.name == "上一轮额度", let cycle = tokenUsage.previousQuotaCycle {
                    info("最后记录：已用 \(cycle.usedPercent.formatted(.number.precision(.fractionLength(0...1))))%", in: periodMenu)
                    if cycle.changedEarly { info("期间周重置时间发生变更", in: periodMenu) }
                    if cycle.reconstructed { info("周期边界按观测记录还原；用量以保留记录为准", in: periodMenu) }
                }
                menu.addItem(item)
                if period.name == "当前周额度" { addCodexDashboardItem() }
            }
            if tokenUsage.periods.allSatisfy({ CodexTokenPricing.dollars($0.estimatedUSD) == "$0.00" }) { mutedLine("暂无可展示的计价用量") }
            addCodexDashboardItem()
            if quota?.weeklyRange() == nil { mutedLine("当前周额度 · 周期暂不可用") }
            mutedLine("更新于 \(tokenUsage.updated.formatted(date: .omitted, time: .standard))")
        } else if tokenUsageError == nil {
            mutedLine(tokenUsageBusy ? "正在计算本地用量…" : "暂无本地用量数据")
        }
        let dateQuery = NSMenuItem(title: "按日期区间查询…", action: #selector(showTokenDateRange), keyEquivalent: "")
        dateQuery.target = self
        menu.addItem(dateQuery)
        if tokenUsageRange != nil {
            let clearQuery = NSMenuItem(title: "清除日期查询", action: #selector(clearTokenDateRange), keyEquivalent: "")
            clearQuery.target = self
            menu.addItem(clearQuery)
        }
        menu.addItem(.separator())
    }
    if activeProvider == .workBuddy, workBuddyEnabled {
        let wbHeading = NSMenuItem()
        wbHeading.view = quotaHeading("WorkBuddy", plan: workBuddyProxy.isWorkBuddyRunning ? "运行中" : "已停止")
        menu.addItem(wbHeading)
        if let state = workBuddyState, let remaining = state.remaining {
            info("当前账号剩余积分：\(remaining.formatted(.number.precision(.fractionLength(0...2)))) \(state.unit)")
        } else {
            info("当前账号剩余积分：" + (workBuddyError ?? (workBuddyBusy ? "正在读取…" : "暂不可用")))
        }
        let accountSummaries = workBuddyAccounts.summaries
        let accountsItem = NSMenuItem(title: "账号池（\(accountSummaries.count)）", action: nil, keyEquivalent: "")
        let accountsMenu = NSMenu()
        for account in accountSummaries {
            let balance = account.remaining.map {
                $0.formatted(.number.precision(.fractionLength(0...2))) + " 积分"
            } ?? "积分暂不可用"
            let status = account.nearestCooldownEnd.map {
                "限流中（\(account.limitedModelCount) 个模型，最近 \($0.formatted(date: .omitted, time: .shortened)) 恢复）"
            } ?? "可用"
            let item = NSMenuItem(title: "\(account.name) · \(balance) · \(status)",
                                  action: #selector(selectWorkBuddyAccount(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = account.id
            item.state = account.preferred ? .on : .off
            item.isEnabled = account.enabled
            accountsMenu.addItem(item)
        }
        if !accountSummaries.isEmpty { accountsMenu.addItem(.separator()) }
        let browserLogin = NSMenuItem(title: workBuddyLoggingIn ? "正在等待浏览器登录…（点击取消）" : "浏览器登录 WorkBuddy 账号…",
                                      action: #selector(loginWorkBuddyInBrowser), keyEquivalent: "")
        browserLogin.target = self
        accountsMenu.addItem(browserLogin)
        accountsItem.submenu = accountsMenu
        menu.addItem(accountsItem)
        let modelsItem = NSMenuItem(title: "模型列表（\(workBuddyModels.count)）", action: nil, keyEquivalent: "")
        let modelsMenu = NSMenu()
        modelsMenu.autoenablesItems = false
        for model in workBuddyModels {
            let rate = model.credits.flatMap { $0.isEmpty ? nil : $0 } ?? "未标注倍率"
            modelsMenu.addItem(modelProbeItem(service: "workbuddy", id: model.id,
                                              title: "\(model.name) · \(rate)", canMeasure: model.type == "chat"))
        }
        if workBuddyModels.isEmpty {
            let item = NSMenuItem(title: "暂无模型数据", action: nil, keyEquivalent: "")
            item.isEnabled = false
            modelsMenu.addItem(item)
        }
        modelsItem.submenu = modelsMenu
        menu.addItem(modelsItem)
        let moreItem = NSMenuItem(title: "更多…", action: nil, keyEquivalent: "")
        let moreMenu = NSMenu()
        let proxyEnabled = NSMenuItem(title: "启用代理", action: #selector(toggleWorkBuddyProxy), keyEquivalent: "")
        proxyEnabled.target = self
        proxyEnabled.state = workBuddyProxy.isWorkBuddyRouteEnabled ? .on : .off
        moreMenu.addItem(proxyEnabled)
        let claudeImport = NSMenuItem(title: "导入 Claude Desktop 3P", action: #selector(importClaudeDesktop3P), keyEquivalent: "")
        claudeImport.target = self
        moreMenu.addItem(claudeImport)
        let t3Import = NSMenuItem(title: t3CodeBusy ? "正在导入到 T3 Code…" : "导入到 T3 Code",
                                  action: #selector(importWorkBuddyToT3Code), keyEquivalent: "")
        t3Import.target = self
        t3Import.isEnabled = !t3CodeBusy
        moreMenu.addItem(t3Import)
        func workBuddyInfo(_ text: String) {
            let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            item.isEnabled = false
            moreMenu.addItem(item)
        }
        if let state = workBuddyState {
            workBuddyInfo(state.checkedIn ? "今日已签到 · 连续 \(state.streakDays) 天" : "今日待签到 · +\(state.todayCredit.formatted()) 积分")
        } else { workBuddyInfo("签到状态暂不可用") }
        let curl = NSMenuItem(title: "复制 curl 示例", action: #selector(copyInstallInstruction(_:)), keyEquivalent: "")
        curl.target = self
        curl.representedObject = workBuddyCurlExample(model: workBuddyModels.first(where: { $0.type == "chat" })?.id ?? "glm-5.3")
        moreMenu.addItem(curl)
        let claim = NSMenuItem(title: workBuddyState?.checkedIn == true ? "今日已签到" : "立即签到",
                               action: #selector(claimWorkBuddyCheckin), keyEquivalent: "")
        claim.target = self
        claim.isEnabled = !workBuddyBusy && workBuddyState?.checkedIn != true && workBuddyState?.checkinActive == true
        moreMenu.addItem(claim)
        let automatic = NSMenuItem(title: "每日自动签到", action: #selector(toggleWorkBuddyAutoCheckin), keyEquivalent: "")
        automatic.target = self
        automatic.state = autoCheckin ? .on : .off
        moreMenu.addItem(automatic)
        let workBuddyRefresh = NSMenuItem(title: workBuddyBusy ? "正在刷新…" : "刷新积分与模型", action: #selector(refreshWorkBuddyNow), keyEquivalent: "")
        workBuddyRefresh.target = self
        workBuddyRefresh.isEnabled = !workBuddyBusy
        moreMenu.addItem(workBuddyRefresh)
        moreItem.submenu = moreMenu
        menu.addItem(moreItem)
        menu.addItem(.separator())
    }
        let refreshNow = NSMenuItem(title: state.refreshing ? "正在刷新…" : "立即刷新",
                                    action: #selector(refreshCurrentProviderNow),
                                    keyEquivalent: "r")
        refreshNow.target = self
        refreshNow.isEnabled = !state.refreshing
        menu.addItem(refreshNow)
        let settings = NSMenuItem(title: "设置…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        if activeProvider == .workBuddy, workBuddyEnabled {
            let debug = NSMenuItem(title: "Debug Mode", action: #selector(toggleDebugMode), keyEquivalent: "")
            debug.target = self
            debug.attributedTitle = rightCheckTitle("Debug Mode", checked: ProxyDebugLog.enabled)
            debug.toolTip = "仅本次运行有效；记录完整请求文本到 ~/Downloads/AISubscriptionBar-Debug，可能包含私人内容"
            menu.addItem(debug)
            if ProxyDebugLog.enabled {
                let logs = NSMenuItem(title: "打开 Debug 日志目录", action: #selector(openDebugLogs), keyEquivalent: "")
                logs.target = self
                menu.addItem(logs)
            }
        }
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 AI Subscription Bar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuTracking = true
        allowLiveMenuUpdate = activeProviderHasEmptyData()
        switch activeProvider {
        case .codex:
            if codexEnabled {
                if quota == nil || error != nil || isQuotaStale(updated) {
                    refresh()
                } else if tokenUsage == nil || tokenUsageError != nil {
                    refreshTokenUsage()
                }
            }
        case .gemini:
            if geminiEnabled {
                if !geminiRefreshing, (geminiQuota == nil || geminiError != nil || isQuotaStale(geminiUpdated)) {
                    refreshGemini()
                }
                if !flowRefreshing, (flowQuota == nil || flowError != nil || isExtendedQuotaStale(flowUpdated)) {
                    refreshFlow()
                }
                if !flowMusicRefreshing, (flowMusicQuota == nil || flowMusicError != nil || isExtendedQuotaStale(flowMusicUpdated)) {
                    refreshFlowMusic()
                }
            }
        case .antigravity:
            if antigravityEnabled {
                if !antigravityRefreshing, (antigravityQuota == nil || antigravityError != nil || isQuotaStale(antigravityUpdated)) {
                    refreshAntigravity()
                } else if antigravityTokenUsage == nil || antigravityTokenUsageError != nil {
                    refreshAntigravityTokenUsage()
                }
                if colabEnabled, !colabRefreshing, (colabQuota == nil || colabError != nil || isExtendedQuotaStale(colabUpdated)) {
                    refreshColab()
                }
            }
        case .colab: break
        case .workBuddy:
            if workBuddyEnabled, !workBuddyBusy, (workBuddyState == nil || workBuddyError != nil || isExtendedQuotaStale(workBuddyUpdated)) {
                refreshWorkBuddy(autoClaim: true)
            }
        }
    }

    @objc func toggleDebugMode() {
        if !ProxyDebugLog.enabled {
            let alert = NSAlert()
            alert.messageText = "开启 Debug Mode？"
            alert.informativeText = "将完整请求文本、工具定义和错误写入 ~/Downloads/AISubscriptionBar-Debug。可能包含私人对话和代码；鉴权头及二进制内容不记录，但文本中的敏感信息无法全部自动识别。关闭或重启应用后停止记录，已有文件需手动清理。"
            alert.addButton(withTitle: "开启")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        ProxyDebugLog.enabled.toggle()
        render()
    }

    @objc func openDebugLogs() {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: ProxyDebugLog.directory.path)
    }

    @objc func debugLogFailed(_ notification: Notification) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Debug Mode 已关闭"
        alert.informativeText = notification.userInfo?["error"] as? String ?? "无法写入日志，代理请求不受影响。"
        alert.runModal()
        render()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuTracking = false
        allowLiveMenuUpdate = false
        render()
    }

    @objc func measureModel(_ sender: NSButton) {
        guard let button = sender as? ModelProbeButton, button.isEnabled else { return }
        let service = button.service, id = button.modelID
        let key = "\(service):\(id)"
        if case .measuring? = modelLatencies[key] { return }
        modelLatencies[key] = .measuring
        button.show(.measuring)
        let started = ProcessInfo.processInfo.systemUptime
        let request: [String: Any] = ["model": id, "messages": [["role": "user", "content": "请只回复 OK"]], "stream": true]
        var streamFailed = false
        let onData: (Data) -> Void = { data in
            if String(data: data, encoding: .utf8)?.contains("upstream_error") == true { streamFailed = true }
        }
        let completion: (Error?) -> Void = { [weak self, weak button] error in
            let seconds = ProcessInfo.processInfo.systemUptime - started
            let failed = error != nil || streamFailed
            RunLoop.main.perform(inModes: [.common, .eventTracking]) { [weak self] in
                let result: ModelLatency = failed ? .failed(seconds) : .measured(seconds)
                self?.modelLatencies[key] = result
                button?.show(result)
            }
        }
        if service == "workbuddy" {
            workBuddyClient.chat(request, onStart: {}, onData: onData, completion: completion)
        }
    }

    @objc func refreshWorkBuddyNow() { refreshWorkBuddy(forceRefreshModels: true) }

    func refreshWorkBuddy(autoClaim: Bool = false, forceRefreshModels: Bool = false) {
        guard workBuddyEnabled, !workBuddyBusy else { return }
        guard workBuddyCLIInstalled else {
            workBuddyError = "未检测到 WorkBuddy CLI，请安装并登录"
            render()
            return
        }
        lastWorkBuddyBackgroundRefresh = Date()
        workBuddyBusy = true
        render()
        let shouldAutoClaim = autoClaim && autoCheckin
        DispatchQueue.global(qos: .utility).async {
            let models = try? self.workBuddyClient.models(forceRefresh: forceRefreshModels)
            let result = Result { () -> WorkBuddyAccountState in
                if self.workBuddyAccounts.summaries.isEmpty { _ = try self.workBuddyAccounts.importCurrentAccount() }
                let summaries = self.workBuddyAccounts.summaries
                var attempts = (UserDefaults.standard.dictionary(forKey: "workBuddyLastAutoCheckins") ?? [:])
                    .compactMapValues { ($0 as? NSNumber)?.doubleValue }
                var states: [String: WorkBuddyAccountState] = [:]
                var firstState: WorkBuddyAccountState?
                var lastError: Error?
                for account in summaries {
                    do {
                        var state = try self.workBuddyClient.snapshot(accountID: account.id)
                        if shouldAutoClaim && shouldAutoCheckinWorkBuddy(state, lastAttempt: attempts[account.id]) {
                            attempts[account.id] = Date().timeIntervalSince1970
                            UserDefaults.standard.set(attempts, forKey: "workBuddyLastAutoCheckins")
                            state = try self.workBuddyClient.claimCheckin(accountID: account.id)
                        }
                        states[account.id] = state
                        if firstState == nil { firstState = state }
                    } catch { lastError = error }
                }
                let balances = states.compactMapValues(\.remaining)
                let rotatedID = self.workBuddyAccounts.recordBalances(balances)
                let preferredID = rotatedID ?? self.workBuddyAccounts.summaries.first(where: { $0.preferred })?.id
                if let preferredID, let state = states[preferredID] { return state }
                if let state = firstState { return state }
                throw lastError ?? WorkBuddyError.message("没有可用的 WorkBuddy 账号")
            }
            DispatchQueue.main.async {
                self.workBuddyBusy = false
                if let models { self.workBuddyModels = models }
                switch result {
                case .success(let state):
                    self.workBuddyState = state
                    self.workBuddyUpdated = Date()
                    self.workBuddyError = nil
                case .failure(let error):
                    self.workBuddyError = error.localizedDescription
                }
                self.render()
            }
        }
    }

    @objc func claimWorkBuddyCheckin() {
        guard workBuddyEnabled, !workBuddyBusy else { return }
        workBuddyBusy = true
        render()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try self.workBuddyClient.claimCheckin() }
            DispatchQueue.main.async {
                self.workBuddyBusy = false
                switch result {
                case .success(let state): self.workBuddyState = state; self.workBuddyError = nil
                case .failure(let error): self.workBuddyError = error.localizedDescription
                }
                self.render()
            }
        }
    }

    @objc func toggleWorkBuddyAutoCheckin() {
        guard workBuddyEnabled else { return }
        UserDefaults.standard.set(!autoCheckin, forKey: "workBuddyAutoCheckin")
        resetWorkBuddyTimer()
        render()
        if autoCheckin { refreshWorkBuddy(autoClaim: true) }
    }

    @objc func toggleWorkBuddyProxy() {
        guard workBuddyRouteAvailable else { return }
        try? workBuddyProxy.setWorkBuddyRunning(!workBuddyProxy.isWorkBuddyRouteEnabled)
        render()
    }

    @objc func importClaudeDesktop3P() {
        let alert = NSAlert()
        let proxyWasEnabled = workBuddyProxy.isWorkBuddyRouteEnabled
        do {
            guard workBuddyRouteAvailable else { throw WorkBuddyError.message("请先安装并登录 WorkBuddy") }
            try workBuddyProxy.setWorkBuddyRunning(true)
            try importWorkBuddyClaudeDesktop(port: WorkBuddyProxy.port)
            alert.messageText = "已导入 Claude Desktop 3P"
            alert.informativeText = "已选用 WorkBuddy 配置，只提供 DeepSeek V4.1 Flash，支持选择 effort。重新打开 Claude Desktop 后生效。"
        } catch {
            if !proxyWasEnabled { try? workBuddyProxy.setWorkBuddyRunning(false) }
            alert.alertStyle = .warning
            alert.messageText = "导入 Claude Desktop 3P 失败"
            alert.informativeText = error.localizedDescription
        }
        render()
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc func importWorkBuddyToT3Code() {
        guard workBuddyEnabled, !t3CodeBusy else { return }
        let proxyWasEnabled = workBuddyProxy.isWorkBuddyRouteEnabled
        var models: [WorkBuddyModel] = []
        do {
            guard workBuddyRouteAvailable else { throw WorkBuddyError.message("请先安装并登录 WorkBuddy") }
            try workBuddyProxy.setWorkBuddyRunning(true)
            models = (try? workBuddyClient.models(forceRefresh: true)) ?? workBuddyModels
            guard !models.isEmpty else { throw WorkBuddyError.message("未读到 WorkBuddy 模型列表，请刷新后重试") }
        } catch {
            if !proxyWasEnabled { try? workBuddyProxy.setWorkBuddyRunning(false) }
            showT3CodeImportResult(.failure(error))
            return
        }
        // npm 安装 Pi 可能耗时数十秒，不能阻塞菜单。
        t3CodeBusy = true
        render()
        let installed = t3CodeInstalled
        importQueue.async { [weak self] in
            let result = Result {
                let piBinary = try ensurePiBinary()
                try importWorkBuddyT3Code(models: models, piBinary: piBinary)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.t3CodeBusy = false
                if case .failure = result, !proxyWasEnabled { try? self.workBuddyProxy.setWorkBuddyRunning(false) }
                self.showT3CodeImportResult(result, models: models, t3Installed: installed)
            }
        }
    }

    func showT3CodeImportResult(_ result: Result<Void, Error>, models: [WorkBuddyModel] = [],
                                t3Installed: Bool = true) {
        let alert = NSAlert()
        switch result {
        case .success:
            let chatCount = models.filter { $0.type == "chat" }.count
            alert.messageText = "已导入到 T3 Code"
            alert.informativeText = "已写入 WorkBuddy provider（Pi 驱动，\(chatCount) 个对话模型）并指向本机代理。"
                + (t3Installed ? "重新打开 T3 Code 后生效。" : "未检测到 T3 Code，装好后打开即可看到 WorkBuddy。")
        case .failure(let error):
            alert.alertStyle = .warning
            alert.messageText = "导入到 T3 Code 失败"
            alert.informativeText = error.localizedDescription
        }
        render()
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc func loginWorkBuddyInBrowser() {
        if workBuddyLoggingIn {
            workBuddyLoginCancelled = true
            workBuddyLoggingIn = false
            render()
            return
        }
        workBuddyLoggingIn = true
        workBuddyLoginCancelled = false
        render()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let result = Result { () -> WorkBuddyAccountSummary in
                let session = try self.workBuddyClient.startBrowserLogin()
                DispatchQueue.main.async {
                    NSWorkspace.shared.open(session.authURL)
                }
                return try self.workBuddyClient.completeBrowserLogin(session) {
                    self.workBuddyLoginCancelled
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let wasCancelled = self.workBuddyLoginCancelled
                self.workBuddyLoggingIn = false
                self.workBuddyLoginCancelled = false
                self.render()
                guard !wasCancelled else { return }
                let alert = NSAlert()
                switch result {
                case .success(let account):
                    alert.messageText = "WorkBuddy 账号已保存"
                    alert.informativeText = account.name
                    self.refreshWorkBuddy(autoClaim: true)
                case .failure(let error):
                    alert.alertStyle = .warning
                    alert.messageText = "WorkBuddy 浏览器登录失败"
                    alert.informativeText = error.localizedDescription
                }
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }


    @objc func selectWorkBuddyAccount(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        try? workBuddyAccounts.prefer(id)
        refreshWorkBuddy()
        render()
    }

    @objc func copyInstallInstruction(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        let alert = NSAlert()
        alert.messageText = "已复制到剪贴板"
        alert.informativeText = text
        alert.runModal()
    }

    @objc func selectDateRangePreset(_ sender: NSButton) {
        let now = Date()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let start: Date
        switch sender.tag {
        case 7: start = calendar.date(byAdding: .day, value: -6, to: now) ?? now
        case 30: start = calendar.date(byAdding: .day, value: -29, to: now) ?? now
        default: start = calendar.dateInterval(of: .month, for: now)?.start ?? now
        }
        tokenStartPicker?.maxDate = now
        tokenEndPicker?.maxDate = now
        tokenStartPicker?.dateValue = start
        tokenEndPicker?.dateValue = now
    }

    @objc func showTokenDateRange() {
        if let window = tokenDateWindow {
            tokenStartPicker?.maxDate = Date()
            tokenEndPicker?.maxDate = Date()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 292),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "按日期查询用量"
        window.isReleasedWhenClosed = false
        window.center()
        applyGlassBackdrop(to: window)
        guard let content = window.contentView else { return }
        content.addSubview(glassIconBadge("calendar", frame: NSRect(x: 24, y: 230, width: 38, height: 38)))
        content.addSubview(centeredLabel("查询历史用量", frame: NSRect(x: 74, y: 247, width: 322, height: 24), size: 19, weight: .bold))
        content.addSubview(centeredLabel("选择起止日期，汇总区间费用与输出速率", frame: NSRect(x: 74, y: 229, width: 322, height: 16), size: 11.5, color: .secondaryLabelColor))

        // Quick-select preset pills
        let presets: [(String, Int)] = [("近 7 天", 7), ("近 30 天", 30), ("本月", 0)]
        for (i, preset) in presets.enumerated() {
            let btn = NSButton(title: preset.0, target: self, action: #selector(selectDateRangePreset(_:)))
            btn.tag = preset.1
            btn.bezelStyle = .recessed
            btn.setButtonType(.momentaryPushIn)
            btn.font = .systemFont(ofSize: 11.5, weight: .medium)
            btn.frame = NSRect(x: 24 + CGFloat(i) * 80, y: 186, width: 72, height: 24)
            content.addSubview(btn)
        }

        content.addSubview(CardSurface(frame: NSRect(x: 24, y: 74, width: 372, height: 98), cornerRadius: 14))
        let divider = NSBox(frame: NSRect(x: 40, y: 122.5, width: 340, height: 1))
        divider.boxType = .separator
        content.addSubview(divider)

        let now = Date()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let activeRange = activeProvider == .antigravity ? antigravityTokenUsageRange : tokenUsageRange
        let activeWeek = activeProvider == .antigravity ? antigravityQuota?.weeklyRange(now: now) : quota?.weeklyRange(now: now)
        let start = activeRange?.start ?? activeWeek?.start ?? calendar.startOfDay(for: now)
        let end = activeRange?.end.addingTimeInterval(-1) ?? now
        for (index, name) in ["开始日期", "结束日期"].enumerated() {
            let rowY = CGFloat(134 - index * 48)
            let rowLabel = centeredLabel(name, frame: NSRect(x: 40, y: rowY, width: 88, height: 26), size: 13, weight: .medium)
            let picker = NSDatePicker(frame: NSRect(x: 144, y: rowY, width: 236, height: 26))
            picker.datePickerStyle = .textFieldAndStepper
            picker.datePickerElements = .yearMonthDay
            picker.calendar = calendar
            picker.timeZone = .current
            picker.maxDate = now
            picker.dateValue = index == 0 ? start : end
            picker.setAccessibilityLabel(name)
            content.addSubview(rowLabel)
            content.addSubview(picker)
            if index == 0 { tokenStartPicker = picker } else { tokenEndPicker = picker }
        }
        let hint = centeredLabel("包含首尾两天 · 按当前时区统计", frame: NSRect(x: 24, y: 26, width: 204, height: 18), size: 11, color: .secondaryLabelColor)
        let cancel = NSButton(title: "取消", target: window, action: #selector(NSWindow.performClose(_:)))
        cancel.frame = NSRect(x: 236, y: 20, width: 74, height: 30)
        let query = NSButton(title: "查询", target: self, action: #selector(applyTokenDateRange))
        query.frame = NSRect(x: 318, y: 20, width: 78, height: 30)
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        query.bezelStyle = .rounded
        query.bezelColor = .controlAccentColor
        query.keyEquivalent = "\r"
        [hint, cancel, query].forEach { content.addSubview($0) }
        tokenDateWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func applyTokenDateRange() {
        guard let start = tokenStartPicker?.dateValue, let end = tokenEndPicker?.dateValue else { return }
        let range: DateInterval
        do {
            range = try CodexTokenUsageReader.dateRange(from: start, through: end)
        } catch {
            let alert = NSAlert()
            alert.messageText = "日期区间无效"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return
        }
        tokenDateWindow?.close()
        if activeProvider == .antigravity {
            antigravityTokenUsageRange = range
            antigravityTokenUsage = nil
            antigravityTokenUsageError = nil
            refreshAntigravityTokenUsage()
        } else {
            tokenUsageRange = range
            tokenUsage = nil
            tokenUsageError = nil
            refreshTokenUsage()
        }
        render()
    }

    @objc func selectUsageDevice(_ sender: NSMenuItem) {
        featureDefaults.set(sender.representedObject as? String, forKey: "usageDevice")
        tokenUsage = nil
        refreshTokenUsage()
        render()
    }

    @objc func selectAntigravityUsageDevice(_ sender: NSMenuItem) {
        featureDefaults.set(sender.representedObject as? String, forKey: "antigravityUsageDevice")
        antigravityTokenUsage = nil
        refreshAntigravityTokenUsage()
        render()
    }

    @objc func clearTokenDateRange() {
        if activeProvider == .antigravity {
            antigravityTokenUsageRange = nil
            antigravityTokenUsage?.periods.removeAll { $0.isDateQuery }
            antigravityTokenUsageError = nil
            if antigravityTokenUsage == nil { refreshAntigravityTokenUsage() }
        } else {
            tokenUsageRange = nil
            tokenUsage?.periods.removeAll { $0.isDateQuery }
            tokenUsageError = nil
            if tokenUsage == nil { refreshTokenUsage() }
        }
        render()
    }

    @objc func showSettings() {
        if let window = settingsWindow {
            codexEnabledButton?.state = codexEnabled ? .on : .off
            geminiEnabledButton?.state = geminiEnabled ? .on : .off
            antigravityEnabledButton?.state = antigravityEnabled ? .on : .off
            colabEnabledButton?.state = colabEnabled ? .on : .off
            workBuddyEnabledButton?.state = workBuddyEnabled ? .on : .off
            usageCloudEnabledButton?.state = usageCloudEnabled ? .on : .off
            chromeCookieEnabledButton?.state = chromeCookieEnabled ? .on : .off
            googleCookieField?.stringValue = googleCookie
            colabBaselineField?.stringValue = String(Int(colabBaselineUnits))
            intervalField?.stringValue = String(Int(refreshInterval))
            checkUpdatesButton?.isEnabled = updaterController.updater.canCheckForUpdates
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 724),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "AI Subscription Bar 设置"
        window.isReleasedWhenClosed = false
        window.center()
        applyGlassBackdrop(to: window)
        guard let content = window.contentView else { return }
        content.addSubview(glassIconBadge("slider.horizontal.3", frame: NSRect(x: 24, y: 655, width: 38, height: 38)))
        content.addSubview(label("偏好设置", frame: NSRect(x: 76, y: 672, width: 360, height: 29), size: 23, weight: .semibold))
        content.addSubview(label("按你的工作方式，配置 AI Subscription Bar。", frame: NSRect(x: 76, y: 650, width: 360, height: 18), size: 12, color: .secondaryLabelColor))
        content.addSubview(label("服务与同步", frame: NSRect(x: 26, y: 608, width: 410, height: 20), size: 12, weight: .semibold, color: .secondaryLabelColor))
        content.addSubview(CardSurface(frame: NSRect(x: 24, y: 386, width: 412, height: 214)))

        let codexToggle = NSButton(checkboxWithTitle: "启用 Codex", target: self, action: #selector(settingsChanged))
        codexToggle.state = codexEnabled ? .on : .off
        codexToggle.frame = NSRect(x: 40, y: 564, width: 180, height: 22)
        codexToggle.font = .systemFont(ofSize: 13, weight: .medium)
        codexEnabledButton = codexToggle
        content.addSubview(codexToggle)

        let geminiToggle = NSButton(checkboxWithTitle: "启用 Gemini", target: self, action: #selector(settingsChanged))
        geminiToggle.state = geminiEnabled ? .on : .off
        geminiToggle.frame = NSRect(x: 230, y: 564, width: 186, height: 22)
        geminiToggle.font = .systemFont(ofSize: 13, weight: .medium)
        geminiEnabledButton = geminiToggle
        content.addSubview(geminiToggle)

        let antigravityToggle = NSButton(checkboxWithTitle: "启用 Antigravity", target: self, action: #selector(settingsChanged))
        antigravityToggle.state = antigravityEnabled ? .on : .off
        antigravityToggle.frame = NSRect(x: 40, y: 534, width: 180, height: 22)
        antigravityToggle.font = .systemFont(ofSize: 13, weight: .medium)
        antigravityEnabledButton = antigravityToggle
        content.addSubview(antigravityToggle)

        let colabToggle = NSButton(checkboxWithTitle: "启用 Colab", target: self, action: #selector(settingsChanged))
        colabToggle.state = colabEnabled ? .on : .off
        colabToggle.frame = NSRect(x: 230, y: 534, width: 186, height: 22)
        colabToggle.font = .systemFont(ofSize: 13, weight: .medium)
        colabEnabledButton = colabToggle
        content.addSubview(colabToggle)

        let providerLine = NSBox(frame: NSRect(x: 40, y: 520, width: 376, height: 1))
        providerLine.boxType = .separator
        content.addSubview(providerLine)

        let workBuddy = NSButton(checkboxWithTitle: "启用 WorkBuddy 功能", target: self, action: #selector(settingsChanged))
        workBuddy.state = workBuddyEnabled ? .on : .off
        workBuddy.frame = NSRect(x: 40, y: 486, width: 376, height: 22)
        workBuddy.font = .systemFont(ofSize: 13, weight: .medium)
        workBuddyEnabledButton = workBuddy
        content.addSubview(workBuddy)
        content.addSubview(label("管理账号、积分与本地模型代理", frame: NSRect(x: 60, y: 465, width: 354, height: 17), size: 11, color: .secondaryLabelColor))

        let wbLine = NSBox(frame: NSRect(x: 40, y: 454, width: 376, height: 1))
        wbLine.boxType = .separator
        content.addSubview(wbLine)

        let cloud = NSButton(checkboxWithTitle: "通过 iCloud 同步用量", target: self, action: #selector(settingsChanged))
        cloud.state = usageCloudEnabled ? .on : .off
        cloud.frame = NSRect(x: 40, y: 420, width: 376, height: 22)
        cloud.font = .systemFont(ofSize: 13, weight: .medium)
        cloud.toolTip = "跨设备同步用量统计，不同步对话内容或账号凭据"
        usageCloudEnabledButton = cloud
        content.addSubview(cloud)
        content.addSubview(label("跨设备汇总统计，不同步对话内容", frame: NSRect(x: 60, y: 399, width: 354, height: 17), size: 11, color: .secondaryLabelColor))

        content.addSubview(label("Google AI Pro 与 Colab", frame: NSRect(x: 26, y: 356, width: 410, height: 20), size: 12, weight: .semibold, color: .secondaryLabelColor))
        content.addSubview(CardSurface(frame: NSRect(x: 24, y: 154, width: 412, height: 194)))
        content.addSubview(label("Colab 月度基准算力", frame: NSRect(x: 40, y: 318, width: 220, height: 18), size: 13, weight: .medium))
        let baselineField = NSTextField(string: String(Int(colabBaselineUnits)))
        baselineField.frame = NSRect(x: 332, y: 314, width: 56, height: 24)
        baselineField.alignment = .right
        baselineField.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        baselineField.formatter = NumberFormatter()
        baselineField.delegate = self
        baselineField.setAccessibilityLabel("Colab 月度基准算力单元")
        colabBaselineField = baselineField
        content.addSubview(baselineField)
        content.addSubview(label("CU", frame: NSRect(x: 392, y: 318, width: 28, height: 18), size: 11, color: .secondaryLabelColor))
        let chromeToggle = NSButton(checkboxWithTitle: "自动读取 Chrome Cookie（仅只读查额度）", target: self, action: #selector(settingsChanged))
        chromeToggle.state = chromeCookieEnabled ? .on : .off
        chromeToggle.frame = NSRect(x: 40, y: 282, width: 376, height: 22)
        chromeToggle.font = .systemFont(ofSize: 13, weight: .medium)
        chromeToggle.toolTip = "仅在本地只读读取 Chrome 的 Google Cookie，用于查询官方用量页，不做任何代理或对话请求"
        chromeCookieEnabledButton = chromeToggle
        content.addSubview(chromeToggle)
        let googleLine = NSBox(frame: NSRect(x: 40, y: 268, width: 376, height: 1))
        googleLine.boxType = .separator
        content.addSubview(googleLine)
        content.addSubview(label("手动覆盖 Cookie（可选）", frame: NSRect(x: 40, y: 242, width: 256, height: 18), size: 12, weight: .medium))
        let openUsageBtn = NSButton(title: "打开用量页", target: self, action: #selector(openGeminiUsagePage))
        openUsageBtn.frame = NSRect(x: 316, y: 238, width: 100, height: 24)
        openUsageBtn.bezelStyle = .rounded
        openUsageBtn.controlSize = .small
        content.addSubview(openUsageBtn)
        content.addSubview(label("留空时自动使用 Chrome 登录态；也可手动粘贴 Cookie", frame: NSRect(x: 40, y: 220, width: 376, height: 16), size: 11, color: .secondaryLabelColor))
        let cookieField = NSTextField(string: googleCookie)
        cookieField.frame = NSRect(x: 40, y: 170, width: 376, height: 42)
        cookieField.font = .systemFont(ofSize: 11)
        cookieField.placeholderString = "可选：粘贴 Cookie 请求头覆盖自动读取"
        cookieField.delegate = self
        cookieField.setAccessibilityLabel("Google Cookie 请求头")
        googleCookieField = cookieField
        content.addSubview(cookieField)

        content.addSubview(CardSurface(frame: NSRect(x: 24, y: 78, width: 412, height: 64)))
        content.addSubview(label("自动刷新", frame: NSRect(x: 40, y: 113, width: 200, height: 18), weight: .medium))
        content.addSubview(label("每 5–3600 秒更新一次额度", frame: NSRect(x: 40, y: 92, width: 220, height: 17), size: 11, color: .secondaryLabelColor))
        let field = NSTextField(string: String(Int(refreshInterval)))
        field.frame = NSRect(x: 310, y: 97, width: 70, height: 26)
        field.alignment = .right
        field.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        field.formatter = NumberFormatter()
        field.delegate = self
        field.setAccessibilityLabel("刷新间隔秒数")
        intervalField = field
        content.addSubview(field)
        content.addSubview(label("秒", frame: NSRect(x: 390, y: 100, width: 28, height: 20), color: .secondaryLabelColor))
        let checkUpdates = NSButton(title: "检查更新…", target: updaterController, action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)))
        checkUpdates.frame = NSRect(x: 234, y: 24, width: 92, height: 32)
        checkUpdates.bezelStyle = .rounded
        checkUpdates.isEnabled = updaterController.updater.canCheckForUpdates
        checkUpdatesButton = checkUpdates
        content.addSubview(checkUpdates)
        let save = NSButton(title: "保存设置", target: self, action: #selector(saveSettings))
        save.frame = NSRect(x: 334, y: 24, width: 102, height: 32)
        save.bezelStyle = .rounded
        save.bezelColor = .controlAccentColor
        save.keyEquivalent = "\r"
        settingsSaveButton = save
        content.addSubview(save)
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "未知"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "未知"
        content.addSubview(label("AI Subscription Bar \(version) · Build \(build)", frame: NSRect(x: 26, y: 30, width: 202, height: 18), size: 11, color: .secondaryLabelColor))
        settingsWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func settingsChanged() {
        settingsSaveButton?.isEnabled = true
    }

    func controlTextDidChange(_ obj: Notification) {
        settingsSaveButton?.isEnabled = true
    }

    @objc func saveSettings() {
        guard let field = intervalField else { return }
        let enableCodex = codexEnabledButton?.state == .on
        let enableGemini = geminiEnabledButton?.state == .on
        let enableAntigravity = antigravityEnabledButton?.state == .on
        let showColab = colabEnabledButton?.state == .on
        let enableWorkBuddy = workBuddyEnabledButton?.state == .on
        if !enableCodex && !enableGemini && !enableAntigravity && !enableWorkBuddy {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "请至少启用一个服务"
            alert.informativeText = "请在 Codex、Gemini、Antigravity 或 WorkBuddy 中至少保留一个勾选项。"
            alert.runModal()
            return
        }
        let value = min(3600, max(5, field.doubleValue))
        UserDefaults.standard.set(value, forKey: "refreshInterval")
        featureDefaults.set(enableCodex, forKey: "codexEnabled")
        featureDefaults.set(enableGemini, forKey: "geminiEnabled")
        featureDefaults.set(enableAntigravity, forKey: "antigravityEnabled")
        featureDefaults.set(showColab, forKey: "colabEnabled")
        featureDefaults.set(enableWorkBuddy, forKey: "workBuddyEnabled")
        featureDefaults.set(usageCloudEnabledButton?.state == .on, forKey: "usageCloudEnabled")
        featureDefaults.set(chromeCookieEnabledButton?.state == .on, forKey: "chromeCookieEnabled")
        let cookieValue = googleCookieField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        featureDefaults.set(cookieValue, forKey: "googleCookie")
        if let baselineVal = colabBaselineField?.doubleValue, baselineVal >= 10 {
            let clamped = min(10000, max(10, baselineVal))
            featureDefaults.set(clamped, forKey: "colabBaselineUnits")
            colabBaselineField?.stringValue = String(Int(clamped))
        }
        let current = activeProvider
        activeProvider = current
        field.stringValue = String(Int(value))
        resetTimer()
        if enableCodex {
            tokenUsage = nil
            refreshTokenUsage()
            if current == .codex { refresh() }
        } else {
            quota = nil
            updated = nil
            error = nil
            tokenUsage = nil
            tokenUsageError = nil
        }
        if enableGemini {
            if current == .gemini {
                refreshGemini()
                refreshFlow()
                refreshFlowMusic()
            }
        } else {
            geminiQuota = nil
            geminiUpdated = nil
            geminiError = nil
            flowQuota = nil
            flowUpdated = nil
            flowError = nil
            flowMusicQuota = nil
            flowMusicUpdated = nil
            flowMusicError = nil
        }
        if enableAntigravity {
            antigravityTokenUsage = nil
            refreshAntigravityTokenUsage()
            if current == .antigravity { refreshAntigravity() }
        } else {
            antigravityQuota = nil
            antigravityUpdated = nil
            antigravityError = nil
            antigravityTokenUsage = nil
            antigravityTokenUsageError = nil
        }
        if showColab, enableAntigravity {
            if current == .antigravity { refreshColab() }
        } else {
            colabQuota = nil
            colabUpdated = nil
            colabError = nil
        }
        if enableWorkBuddy, workBuddyCLIInstalled {
            refreshWorkBuddy()
            resetWorkBuddyTimer()
        } else {
            workBuddyTimer?.invalidate()
            workBuddyTimer = nil
            workBuddyState = nil
            workBuddyUpdated = nil
            workBuddyModels = []
            workBuddyError = nil
        }
        applyProxyRouteState()
        render()
        settingsSaveButton?.isEnabled = false
        let alert = NSAlert()
        alert.messageText = "设置已保存"
        alert.runModal()
    }
}

@main
struct AISubscriptionBarMain {
static func main() throws {
signal(SIGPIPE, SIG_IGN)
if CommandLine.arguments.contains("--self-test") {
    let featureSuite = "local.aisubscriptionbar.self-test.\(UUID().uuidString)"
    let featureDefaults = UserDefaults(suiteName: featureSuite)!
    defer { featureDefaults.removePersistentDomain(forName: featureSuite) }
    let settingsDelegate = AppDelegate()
    settingsDelegate.featureDefaults = featureDefaults
    precondition(settingsDelegate.codexEnabled && settingsDelegate.geminiEnabled && settingsDelegate.antigravityEnabled && settingsDelegate.colabEnabled)
    precondition(!settingsDelegate.workBuddyEnabled && !settingsDelegate.usageCloudEnabled)
    precondition(settingsDelegate.availableProviders == [.codex, .gemini, .antigravity])
    precondition(!settingsDelegate.workBuddyRouteAvailable)
    featureDefaults.setVolatileDomain(["codexEnabled": false, "workBuddyEnabled": true],
                                     forName: UserDefaults.argumentDomain)
    precondition(!settingsDelegate.codexEnabled && settingsDelegate.workBuddyEnabled)
    precondition(settingsDelegate.availableProviders == [.gemini, .antigravity, .workBuddy])
    precondition(settingsDelegate.activeProvider == .gemini)
    try CodexTokenUsageReader.selfTest()
    try CodexQuotaHistory.selfTest()
    try CodexResponseTimingReader.selfTest()
    try CodexBackgroundUsageReader.selfTest()
    try CodexUsageSync.selfTest()
    try selfTestWorkBuddyClaudeDesktopImport()
    try selfTestWorkBuddyT3CodeImport()
    let sample = #"{"rateLimits":{"primary":{"usedPercent":99,"windowDurationMins":300},"secondary":null},"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":0,"windowDurationMins":300},"secondary":{"usedPercent":6,"windowDurationMins":10080,"resetsAt":1789368213},"planType":"plus"}}}"#
    let parsed = try JSONDecoder().decode(Quota.self, from: Data(sample.utf8))
    precondition(parsed.title == "5h: 100% · 1w: 94%")
    precondition(parsed.statusBarTitle == "5h: 100%\n1w: 94%")
    precondition(parsed.buckets[0].1.windows[1].label == "7天")
    let reset = Date(timeIntervalSince1970: 1789368213)
    let currentWeek = parsed.weeklyRange(now: reset.addingTimeInterval(-1))!
    precondition(currentWeek.end == reset && currentWeek.duration == 7 * 24 * 60 * 60)
    precondition(parsed.weeklyRange(now: currentWeek.start) == currentWeek)
    precondition(parsed.weeklyRange(now: currentWeek.start.addingTimeInterval(-0.001)) == nil)
    precondition(parsed.weeklyRange(now: reset) == nil)
    precondition(Window(usedPercent: 110, windowDurationMins: nil, resetsAt: nil).remaining == 0)
    precondition(Window(usedPercent: -10, windowDurationMins: 60, resetsAt: nil).remaining == 100)
    precondition(Window(usedPercent: 99.1, windowDurationMins: 60, resetsAt: nil).remaining == 0)
    let legacy = try JSONDecoder().decode(Quota.self, from: Data(#"{"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300}}}"#.utf8))
    precondition(legacy.title == "5h: 75%")
    precondition(legacy.statusBarTitle == "5h\n75%")
    precondition(legacy.weeklyRange() == nil)
    let weekly = try JSONDecoder().decode(Quota.self, from: Data(#"{"rateLimits":{"primary":null,"secondary":{"usedPercent":0,"windowDurationMins":10080}}}"#.utf8))
    precondition(weekly.title == "1w: 100%")
    precondition(weekly.statusBarTitle == "1w\n100%")
    precondition(weekly.weeklyRange() == nil)
    let weeklyPrimary = try JSONDecoder().decode(Quota.self, from: Data(#"{"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":6,"windowDurationMins":10080}}}}"#.utf8))
    precondition(weeklyPrimary.statusBarTitle == "1w\n94%")
    let primaryWithReset = try JSONDecoder().decode(Quota.self, from: Data(#"{"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":6,"windowDurationMins":10080,"resetsAt":1789368213}}}}"#.utf8))
    precondition(primaryWithReset.weeklyRange(now: reset.addingTimeInterval(-1)) == currentWeek)
    let empty = try JSONDecoder().decode(Quota.self, from: Data(#"{"rateLimits":null,"rateLimitsByLimitId":{}}"#.utf8))
    precondition(empty.title == "额度暂无")
    precondition(empty.statusBarTitle == "额度暂无")
    let pendingCheckin = WorkBuddyAccountState(remaining: 1, unit: "积分", checkedIn: false,
                                                checkinActive: true, todayCredit: 1, streakDays: 0)
    precondition(shouldAutoCheckinWorkBuddy(pendingCheckin, lastAttempt: nil))
    precondition(!shouldAutoCheckinWorkBuddy(pendingCheckin, lastAttempt: Date().timeIntervalSince1970))
    precondition(modelLatencyTier(1.99) == 0 && modelLatencyTier(2) == 1)
    precondition(modelLatencyTier(4.99) == 1 && modelLatencyTier(5) == 2)
    let cleanHealth = try runCommand("sh", ["-c", "printf '%s' '{\"ok\":true}'; printf '%s' warning >&2"],
                                     timeout: 5, includeStandardError: false)
    precondition(cleanHealth == "{\"ok\":true}")
    precondition(workBuddyInstallURL.hasPrefix("https://"))
    precondition(workBuddyCurlExample(model: "test-model").contains("/workbuddy/v1/chat/completions"))
    precondition(workBuddyCurlExample(model: "test-model").contains("Bearer workbuddy-local"))
    precondition(workBuddyRotationCredits(previousBalance: nil, currentBalance: 2500, accumulated: 0) == 0)
    precondition(workBuddyRotationCredits(previousBalance: 2500, currentBalance: 2440, accumulated: 45) == 105)
    precondition(workBuddyRotationCredits(previousBalance: 2440, currentBalance: 2500, accumulated: 45) == 45)
    WorkBuddyClient.selfTest()
    WorkBuddyAccountPool.selfTest()
    WorkBuddyProxy.selfTest()
    try ProxyDebugLog.selfTest()
    try GoogleAIQuotaSelfTest.run()
    print("PASS: 配额解析、Google AI Pro（Gemini / Antigravity / Colab）、本地 Token 统计、账号限流识别、WorkBuddy Chat 转发与 T3 Code 导入")
} else if CommandLine.arguments.contains("--check-antigravity-usage") {
    let quota = try? AntigravityQuotaReader.readQuota()
    let cloud = UserDefaults.standard.bool(forKey: "usageCloudEnabled")
        ? CodexUsageSync(cloud: AntigravityTokenUsageReader.cloudDirectory, cache: AntigravityTokenUsageReader.cacheDirectory)
        : nil
    let snapshot = try AntigravityTokenUsageReader().read(
        weeklyRange: quota?.weeklyRange(),
        sync: cloud,
        device: UserDefaults.standard.string(forKey: "antigravityUsageDevice")
    )
    print("Antigravity 本机 Token 用量 · \(snapshot.timeZone)")
    if let message = snapshot.syncMessage { print(message) }
    for warning in snapshot.usageWarnings { print("⚠ " + warning) }
    for device in snapshot.devices { print("设备：\(device.name)；数据更新：\(device.updated?.description ?? "暂无")") }
    for period in snapshot.periods {
        print("\(period.name)：\(CodexTokenPricing.dollars(period.estimatedUSD))；\(try period.total.total) tokens")
        for (group, amounts) in period.models.sorted(by: { $0.key.model < $1.key.model }) {
            let costs = period.costs[group] ?? CodexTokenCosts()
            let performance = period.performance[group] ?? CodexOutputPerformance()
            print("  \(group.model)：\(CodexTokenPricing.dollars(costs.total))；\(performance.label)；\(performance.sampleLabel)；" + costs.rows(amounts: amounts).joined(separator: "；"))
        }
    }
    print("读取失败：\(snapshot.unreadableFiles)；跳过异常或缺失记录：\(snapshot.skippedEvents)")
} else if CommandLine.arguments.contains("--check-google") {
    let cookie = UserDefaults.standard.string(forKey: "googleCookie")
    do { print("Gemini：\(try GeminiQuotaReader.readQuota(cookieHeader: cookie).title)") }
    catch { print("Gemini：\(error.localizedDescription)") }
    do {
        let flow = try FlowQuotaReader.readQuota(cookieHeader: cookie)
        print("Flow：\(flow.balanceText)（\(flow.remainingPercent)%）")
    } catch { print("Flow：\(error.localizedDescription)") }
    do {
        let music = try FlowMusicQuotaReader.readQuota()
        let tier = music.subscriptionTier.map { " · \($0)" } ?? ""
        print("Flow Music：\(music.balanceText)（\(music.remainingPercent)%）\(tier)")
    } catch { print("Flow Music：\(error.localizedDescription)") }
    do { print("Antigravity：\(try AntigravityQuotaReader.readQuota().constrainedStatusBarTitle.replacingOccurrences(of: "\n", with: " · "))") }
    catch { print("Antigravity：\(error.localizedDescription)") }
    do {
        let colab = try ColabQuotaReader.readQuota(cookieHeader: cookie)
        print("Colab：\(colab.balanceText)（\(colab.remainingPercent)%），\(colab.rateText)，活跃实例 \(colab.activeAssignments)")
    } catch { print("Colab：\(error.localizedDescription)") }
} else if CommandLine.arguments.contains("--check-token-usage") {
    let quota = try? readQuota()
    let weeklyRange = quota?.weeklyRange()
    let cloud = UserDefaults.standard.bool(forKey: "usageCloudEnabled") ? CodexUsageSync() : nil
    let snapshot = try readTokenUsage(CodexTokenUsageReader(), quota: quota, quotaObservedAt: Date(),
        historyData: UserDefaults.standard.data(forKey: CodexQuotaHistory.defaultsKey), sync: cloud,
        device: UserDefaults.standard.string(forKey: "usageDevice")).snapshot
    print("本机 Token 用量 · \(snapshot.timeZone)")
    if let message = snapshot.syncMessage { print(message) }
    for warning in snapshot.usageWarnings { print("⚠ " + warning) }
    for device in snapshot.devices { print("设备：\(device.name)；数据更新：\(device.updated?.description ?? "暂无")") }
    if weeklyRange == nil { print("当前周额度：周期暂不可用") }
    for period in snapshot.periods {
        print("\(period.name)：\(CodexTokenPricing.dollars(period.estimatedUSD))；\(try period.total.total) tokens；\(period.interval.start) 至 \(period.interval.end)")
        for (group, amounts) in period.models.sorted(by: { $0.key.title < $1.key.title }) {
            let costs = period.costs[group] ?? CodexTokenCosts()
            let performance = period.performance[group] ?? CodexOutputPerformance()
            print("  \(group.title)：\(CodexTokenPricing.dollars(costs.total))；\(performance.label)；\(performance.sampleLabel)；" + costs.rows(amounts: amounts).joined(separator: "；"))
        }
    }
    print("读取失败：\(snapshot.unreadableFiles)；跳过异常或缺失用量：\(snapshot.skippedEvents)")
} else if CommandLine.arguments.contains("--check-workbuddy") {
    let accounts = WorkBuddyAccountPool()
    let client = WorkBuddyClient(accounts: accounts)
    let state = try client.snapshot()
    let models = try client.models(forceRefresh: true)
    print("\(state.balanceText)；\(state.checkedIn ? "今日已签到" : "今日待签到")；模型 \(models.count) 个（\(client.lastModelsSource)）；账号 \(accounts.summaries.count) 个")
    for model in models {
        let rate = model.credits ?? "-"
        let ctx = model.maxInput.map { " · ctx \($0)" } ?? ""
        print("  - \(model.id) | \(model.name) | \(model.type) | \(rate)\(ctx)")
    }
    } else if CommandLine.arguments.contains("--serve-proxy") {
        let accounts = WorkBuddyAccountPool()
        let client = WorkBuddyClient(accounts: accounts)
        let proxy = WorkBuddyProxy(client: client)
        // 由 setWorkBuddyRunning 决定是否真的监听：关闭时不占用端口。
        try proxy.setWorkBuddyRunning(ProcessInfo.processInfo.environment["CODEX_HELPER_WORKBUDDY"] != "0")
        print("Chat proxy listening on 127.0.0.1:\(WorkBuddyProxy.port)")
        RunLoop.main.run()
} else if CommandLine.arguments.contains("--check") {
    do { print("当前账户剩余：\(try readQuota().title)") }
    catch {
        print((error as? QueryError)?.rawValue ?? QueryError.response.rawValue)
        if !(error is QueryError) {
            let detail = error as NSError
            print("诊断：\(type(of: error)) / \(detail.domain) / \(detail.code)")
            if case DecodingError.keyNotFound(let key, _) = error { print("缺失字段：\(key.stringValue)") }
            if case DecodingError.typeMismatch(_, let context) = error { print("类型不匹配：\(context.codingPath.map { $0.stringValue }.joined(separator: "."))") }
        }
        exit(1)
    }
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
}
}
