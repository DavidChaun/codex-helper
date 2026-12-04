import AppKit
import CommonCrypto
import Foundation
import Security
import SQLite3

// MARK: - Provider Switching

enum QuotaProvider: String, CaseIterable {
    case codex
    case gemini
    case antigravity
    case colab
    case workBuddy

    static let defaultsKey = "activeQuotaProvider"

    var displayName: String {
        switch self {
        case .codex: return "Codex"
        case .gemini: return "Gemini"
        case .antigravity: return "Antigravity"
        case .colab: return "Colab"
        case .workBuddy: return "WorkBuddy"
        }
    }

    var shortBarPrefix: String {
        switch self {
        case .codex: return ""
        case .gemini: return "G"
        case .antigravity: return "AG"
        case .colab: return "CU"
        case .workBuddy: return "credits"
        }
    }
}

enum AntigravityStatusBarGroup: String {
    case gemini
    case other

    static let defaultsKey = "antigravityStatusBarGroup"
}

// MARK: - Shared Google AI Quota Errors

enum GoogleQuotaError: LocalizedError, Equatable {
    case missingAuth(String)
    case consumerTierMigrated
    case network(String)
    case parse(String)
    case timeout(String)

    var errorDescription: String? {
        switch self {
        case .missingAuth(let message): return message
        case .consumerTierMigrated:
            return "Google AI Pro 个人账号已不再支持 Gemini CLI OAuth，请在设置中粘贴 Gemini Cookie 或切换至 Antigravity 查看"
        case .network(let message): return message
        case .parse(let message): return message
        case .timeout(let message): return message
        }
    }
}

// MARK: - Colab Quota Model

struct ColabQuota: Equatable {
    let currentBalance: Double
    let consumptionRateHourly: Double
    let activeAssignments: Int
    let subscriptionTier: String?
    let baselineUnits: Double
    let sourceLabel: String

    var remainingPercent: Int {
        guard baselineUnits > 0 else { return 0 }
        let ratio = (currentBalance / baselineUnits) * 100.0
        return Int(max(0, min(100, ratio)).rounded(.down))
    }

    var balanceText: String {
        String(format: "%.2f CU", currentBalance)
    }

    var rateText: String {
        if consumptionRateHourly <= 0.0001 {
            return "当前未消耗（0.00 CU/hr）"
        }
        return String(format: "当前消耗 %.2f CU/hr", consumptionRateHourly)
    }
}

// MARK: - Loopback TLS Delegate (Only for 127.0.0.1 / localhost)

private final class LoopbackTLSDelegate: NSObject, URLSessionDelegate {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let host = challenge.protectionSpace.host
        if (host == "127.0.0.1" || host == "localhost"),
           challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

// MARK: - HTTP & Parsing Helpers

func synchronousHTTPRequest(_ request: URLRequest, timeout: TimeInterval = 15,
                            allowLoopbackSelfSigned: Bool = false) throws -> (Data, HTTPURLResponse) {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = timeout
    config.timeoutIntervalForResource = timeout
    config.httpCookieAcceptPolicy = .never
    config.httpShouldSetCookies = false
    let delegate: URLSessionDelegate? = allowLoopbackSelfSigned ? LoopbackTLSDelegate() : nil
    let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }

    let semaphore = DispatchSemaphore(value: 0)
    var responseData: Data?
    var httpResponse: HTTPURLResponse?
    var requestError: Error?

    let task = session.dataTask(with: request) { data, response, error in
        responseData = data
        httpResponse = response as? HTTPURLResponse
        requestError = error
        semaphore.signal()
    }
    task.resume()

    if semaphore.wait(timeout: .now() + timeout + 1) == .timedOut {
        task.cancel()
        throw GoogleQuotaError.timeout("请求超时，请检查网络或代理设置")
    }
    if let error = requestError {
        throw GoogleQuotaError.network("网络请求失败：\(error.localizedDescription)")
    }
    guard let data = responseData, let response = httpResponse else {
        throw GoogleQuotaError.network("未收到服务器响应")
    }
    return (data, response)
}

func parseISO8601Timestamp(_ raw: Any?) -> Double? {
    if let number = raw as? Double, number.isFinite, number > 1_000_000_000 {
        return number > 10_000_000_000 ? number / 1000.0 : number
    }
    if let number = raw as? Int, number > 1_000_000_000 {
        let value = Double(number)
        return value > 10_000_000_000 ? value / 1000.0 : value
    }
    guard let text = raw as? String, !text.isEmpty else { return nil }
    if let numeric = Double(text), numeric.isFinite, numeric > 1_000_000_000 {
        return numeric > 10_000_000_000 ? numeric / 1000.0 : numeric
    }
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = fractional.date(from: text) { return date.timeIntervalSince1970 }
    let standard = ISO8601DateFormatter()
    standard.formatOptions = [.withInternetDateTime]
    if let date = standard.date(from: text) { return date.timeIntervalSince1970 }
    return nil
}

func stripGoogleXSSIPrefix(_ data: Data) -> Data {
    guard var text = String(data: data, encoding: .utf8) else { return data }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix(")]}'") {
        if let newline = trimmed.firstIndex(of: "\n") {
            text = String(trimmed[trimmed.index(after: newline)...])
            return Data(text.utf8)
        }
        return Data(trimmed.dropFirst(4).utf8)
    }
    return data
}

func normalizedRemainingFraction(_ raw: Any?) -> Double? {
    if let num = raw as? Double, num.isFinite {
        return num > 1.0 ? max(0, min(1, num / 100.0)) : max(0, min(1, num))
    }
    if let num = raw as? Int {
        let value = Double(num)
        return value > 1.0 ? max(0, min(1, value / 100.0)) : max(0, min(1, value))
    }
    if let str = raw as? String, let num = Double(str), num.isFinite {
        return num > 1.0 ? max(0, min(1, num / 100.0)) : max(0, min(1, num))
    }
    return nil
}

func inferWindowMinutes(from identifier: String?, displayName: String? = nil) -> Int? {
    let combined = [identifier, displayName].compactMap { $0?.lowercased() }.joined(separator: " ")
    if combined.contains("5h") || combined.contains("five_hour") || combined.contains("five-hour")
        || combined.contains("5-hour") || combined.contains("5 hour") || combined.contains("session") {
        return 300
    }
    if combined.contains("weekly") || combined.contains("week") || combined.contains("7d") || combined.contains("1w") {
        return 10080
    }
    if combined.contains("daily") || combined.contains("day") || combined.contains("24h") || combined.contains("1d") {
        return 1440
    }
    return nil
}

// MARK: - Antigravity Quota Reader

enum AntigravityQuotaReader {
    static let installCommand = "brew install --cask antigravity-cli"
    static let summaryEndpoints = [
        "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
        "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary"
    ]

    static func agyExecutable() -> String? {
        if let override = ProcessInfo.processInfo.environment["ANTIGRAVITY_CLI_PATH"], !override.isEmpty {
            return FileManager.default.isExecutableFile(atPath: override) ? override : nil
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "/Applications/Antigravity.app/Contents/Resources/app/bin/agy",
            "/Applications/Gemini.app/Contents/Helpers/agy",
            "\(home)/Applications/Gemini.app/Contents/Helpers/agy",
            "/Applications/Gemini.app/Contents/Resources/agy",
            "\(home)/Applications/Gemini.app/Contents/Resources/agy",
            "/Applications/Gemini.app/Contents/MacOS/agy",
            "\(home)/Applications/Gemini.app/Contents/MacOS/agy"
        ]
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return found
        }
        for appPath in ["/Applications/Gemini.app/Contents", "\(home)/Applications/Gemini.app/Contents"] {
            if let enumerator = FileManager.default.enumerator(atPath: appPath) {
                while let rel = enumerator.nextObject() as? String {
                    if rel.hasSuffix("/agy") || rel == "agy" {
                        let full = "\(appPath)/\(rel)"
                        if FileManager.default.isExecutableFile(atPath: full) { return full }
                    }
                }
            }
        }
        return executable(named: "agy")
    }

    static func readQuota() throws -> Quota {
        var errors: [String] = []

        // 1. Try local Antigravity language server (if Antigravity.app is running)
        if let local = try? readFromLocalLanguageServer() {
            return local
        }

        // 2. Try agy CLI print mode (`agy -p /usage --output-format json`)
        if let agyPath = agyExecutable() {
            do {
                return try readFromAgyCLI(path: agyPath)
            } catch {
                errors.append(error.localizedDescription)
            }
        }

        // 3. Try local OAuth credentials directly against Cloud Code retrieveUserQuotaSummary
        if let token = loadAntigravityAccessToken() {
            do {
                return try readFromCloudCodeOAuth(accessToken: token)
            } catch {
                errors.append(error.localizedDescription)
            }
        }

        if let first = errors.first {
            throw GoogleQuotaError.network(first)
        }
        throw GoogleQuotaError.missingAuth("未检测到运行中的 Antigravity 或已登录的 agy CLI，请先启动 Antigravity 或运行 agy 登录")
    }

    // MARK: Strategy 1 — Local Language Server

    private struct LocalServerCandidate {
        let pid: Int
        let csrfToken: String
        let extensionPort: Int?
        let extensionCsrf: String?
    }

    private static func discoverLocalServers() -> [LocalServerCandidate] {
        guard let output = try? runCommand("ps", ["-ax", "-o", "pid=,command="], timeout: 3, includeStandardError: false) else {
            return []
        }
        var results: [LocalServerCandidate] = []
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let lower = line.lowercased()
            let isLanguageServer = lower.contains("language_server") || lower.contains("language-server")
            let isAntigravity = lower.contains("antigravity")
            guard isLanguageServer && isAntigravity else { continue }
            guard let space = line.firstIndex(where: { $0 == " " || $0 == "\t" }),
                  let pid = Int(line[..<space]) else { continue }
            let cmd = String(line[space...])
            guard let csrf = extractFlag("--csrf_token", from: cmd), !csrf.isEmpty else { continue }
            let extPort = extractFlag("--extension_server_port", from: cmd).flatMap(Int.init)
            let extCsrf = extractFlag("--extension_server_csrf_token", from: cmd)
            results.append(LocalServerCandidate(pid: pid, csrfToken: csrf, extensionPort: extPort, extensionCsrf: extCsrf))
        }
        return results
    }

    static func extractFlag(_ flag: String, from command: String) -> String? {
        let parts = command.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        for (idx, part) in parts.enumerated() {
            if part == flag, idx + 1 < parts.count {
                return parts[idx + 1]
            }
            if part.hasPrefix(flag + "=") {
                return String(part.dropFirst(flag.count + 1))
            }
        }
        return nil
    }

    private static func listeningPorts(for pid: Int) -> [Int] {
        guard let output = try? runCommand("lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", "\(pid)"],
                                           timeout: 3, includeStandardError: false) else {
            return []
        }
        var ports: [Int] = []
        let regex = try? NSRegularExpression(pattern: #":(\d+)\s+\(LISTEN\)"#)
        for line in output.split(separator: "\n") {
            let s = String(line)
            if let match = regex?.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
               let range = Range(match.range(at: 1), in: s),
               let port = Int(s[range]), !ports.contains(port) {
                ports.append(port)
            }
        }
        return ports
    }

    private static func readFromLocalLanguageServer() throws -> Quota? {
        let servers = discoverLocalServers()
        guard !servers.isEmpty else { return nil }
        for server in servers {
            let ports = listeningPorts(for: server.pid)
            for port in ports {
                if let quota = tryLocalEndpoint(scheme: "https", port: port, csrf: server.csrfToken) {
                    return quota
                }
            }
            if let extPort = server.extensionPort {
                let csrf = server.extensionCsrf ?? server.csrfToken
                if let quota = tryLocalEndpoint(scheme: "http", port: extPort, csrf: csrf) {
                    return quota
                }
            }
        }
        return nil
    }

    private static func tryLocalEndpoint(scheme: String, port: Int, csrf: String) -> Quota? {
        func post(_ method: String) -> Data? {
            guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/\(method)") else {
                return nil
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
            if !csrf.isEmpty { req.setValue(csrf, forHTTPHeaderField: "X-Codeium-Csrf-Token") }
            req.httpBody = Data("{}".utf8)
            guard let (data, resp) = try? synchronousHTTPRequest(req, timeout: 3, allowLoopbackSelfSigned: true),
                  (200..<300).contains(resp.statusCode) else { return nil }
            return data
        }

        let plan = post("GetUserStatus").flatMap { parsePlanFromUserStatus($0) }
        if let summaryData = post("RetrieveUserQuotaSummary"),
           let quota = try? parseQuotaSummaryJSON(summaryData, defaultPlan: plan),
           !quota.buckets.isEmpty {
            return quota
        }
        if let statusData = post("GetUserStatus"),
           let quota = try? parseLegacyUserStatusJSON(statusData),
           !quota.buckets.isEmpty {
            return quota
        }
        return nil
    }

    // MARK: Strategy 2 — agy CLI Print Mode

    private static func readFromAgyCLI(path: String) throws -> Quota {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["-p", "/usage", "--output-format", "json"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        env["BROWSER"] = "/usr/bin/false"
        process.environment = env
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ai-subscription-bar-agy-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        process.currentDirectoryURL = tempDir

        do { try process.run() }
        catch { throw GoogleQuotaError.network("无法启动 agy CLI") }

        let timeoutTask = DispatchWorkItem {
            if process.isRunning { process.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 25, execute: timeoutTask)
        defer { timeoutTask.cancel() }

        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw GoogleQuotaError.missingAuth("agy /usage 执行失败，请在终端运行 agy 确认已登录")
        }
        return try parseQuotaSummaryJSON(data, defaultPlan: "AI Pro")
    }

    // MARK: Strategy 3 — Cloud Code OAuth Fallback

    private static func loadAntigravityAccessToken() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token"),
            home.appendingPathComponent(".codexbar/antigravity/oauth_creds.json")
        ]
        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let token = (json["access_token"] as? String) ?? (json["accessToken"] as? String)
            guard let token, !token.isEmpty else { continue }
            if let expiry = parseISO8601Timestamp(json["expiry_date"] ?? json["expiry"] ?? json["expiresAt"]),
               expiry < Date().timeIntervalSince1970 + 30 {
                continue
            }
            return token
        }
        return nil
    }

    private static func readFromCloudCodeOAuth(accessToken: String) throws -> Quota {
        var mergedBuckets: [String: Bucket] = [:]
        var lastError: Error?
        let body = Data(#"{"metadata":{"ideName":"antigravity","extensionName":"antigravity","locale":"en"}}"#.utf8)
        for endpoint in summaryEndpoints {
            guard let url = URL(string: endpoint) else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("antigravity/hub/2.9.1 darwin/arm64", forHTTPHeaderField: "User-Agent")
            req.httpBody = body
            do {
                let (data, resp) = try synchronousHTTPRequest(req, timeout: 10)
                if resp.statusCode == 401 || resp.statusCode == 403 {
                    lastError = GoogleQuotaError.missingAuth("Antigravity 登录已过期，请重新打开 Antigravity 或运行 agy 登录")
                    continue
                }
                guard (200..<300).contains(resp.statusCode) else { continue }
                let parsed = try parseQuotaSummaryJSON(data, defaultPlan: "AI Pro")
                for (id, bucket) in parsed.buckets where mergedBuckets[id] == nil {
                    mergedBuckets[id] = bucket
                }
                if mergedBuckets.keys.contains(where: { $0.lowercased().contains("gemini") }) {
                    break
                }
            } catch {
                lastError = error
            }
        }
        guard !mergedBuckets.isEmpty else {
            throw lastError ?? GoogleQuotaError.parse("无法解析 Antigravity 额度数据")
        }
        return Quota(rateLimits: nil, rateLimitsByLimitId: mergedBuckets)
    }

    // MARK: Parsers

    static func parsePlanFromUserStatus(_ data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let status = (root["userStatus"] as? [String: Any]) ?? root
        if let planStatus = status["planStatus"] as? [String: Any],
           let planInfo = planStatus["planInfo"] as? [String: Any],
           let name = planInfo["planName"] as? String, !name.isEmpty {
            return name
        }
        if let tier = status["userTier"] as? [String: Any],
           let name = tier["name"] as? String, !name.isEmpty {
            return name
        }
        return nil
    }

    static func parseQuotaSummaryJSON(_ data: Data, defaultPlan: String? = nil) throws -> Quota {
        guard let root = try? JSONSerialization.jsonObject(with: stripGoogleXSSIPrefix(data)) as? [String: Any] else {
            throw GoogleQuotaError.parse("Antigravity 返回了无法识别的 JSON")
        }
        let groups: [[String: Any]]? =
            (root["groups"] as? [[String: Any]])
            ?? ((root["command"] as? [String: Any])?["data"] as? [String: Any])?["groups"] as? [[String: Any]]
            ?? (root["data"] as? [String: Any])?["groups"] as? [[String: Any]]
        guard let groups, !groups.isEmpty else {
            throw GoogleQuotaError.parse("Antigravity 响应中缺少额度分组数据")
        }

        let plan = (root["planName"] as? String)
            ?? ((root["plan"] as? [String: Any])?["name"] as? String)
            ?? defaultPlan

        var byID: [String: Bucket] = [:]
        for (index, group) in groups.enumerated() {
            let groupName = (group["displayName"] as? String) ?? (group["name"] as? String) ?? "Antigravity \(index + 1)"
            let rawBuckets = (group["buckets"] as? [[String: Any]]) ?? []
            var fiveHour: Window?
            var weekly: Window?
            var fallbackWindows: [Window] = []

            for raw in rawBuckets {
                if raw["disabled"] as? Bool == true { continue }
                let bucketID = (raw["bucketId"] as? String) ?? (raw["id"] as? String) ?? ""
                let displayName = (raw["displayName"] as? String) ?? (raw["window"] as? String)
                let remainingObj = raw["remaining"] as? [String: Any]
                let fraction = normalizedRemainingFraction(
                    remainingObj?["remainingFraction"] ?? raw["remainingFraction"] ?? raw["remaining_fraction"]
                )
                let resetTimestamp = parseISO8601Timestamp(
                    raw["resetTime"] ?? raw["reset_time"] ?? remainingObj?["resetTime"]
                )
                // proto3 JSON omits zero-valued remainingFraction; if resetTime is present and not disabled, treat as 0% remaining.
                let effectiveFraction: Double
                if let fraction {
                    effectiveFraction = fraction
                } else if resetTimestamp != nil {
                    effectiveFraction = 0.0
                } else {
                    continue
                }
                let usedPercent = max(0, min(100, ((1.0 - effectiveFraction) * 10000.0).rounded() / 100.0))
                let mins = inferWindowMinutes(from: bucketID, displayName: displayName)
                let window = Window(usedPercent: usedPercent, windowDurationMins: mins, resetsAt: resetTimestamp)
                if mins == 300 {
                    if fiveHour == nil || window.usedPercent > fiveHour!.usedPercent { fiveHour = window }
                } else if mins == 10080 {
                    if weekly == nil || window.usedPercent > weekly!.usedPercent { weekly = window }
                } else {
                    fallbackWindows.append(window)
                }
            }

            let primary = fiveHour ?? fallbackWindows.first
            let secondary = weekly ?? (fiveHour == nil ? fallbackWindows.dropFirst().first : fallbackWindows.first)
            guard primary != nil || secondary != nil else { continue }
            let key = String(format: "%02d_%@", index, groupName)
            byID[key] = Bucket(limitName: groupName, primary: primary, secondary: secondary, planType: index == 0 ? plan : nil)
        }

        guard !byID.isEmpty else {
            throw GoogleQuotaError.parse("Antigravity 暂无可用额度窗口")
        }
        return Quota(rateLimits: nil, rateLimitsByLimitId: byID)
    }

    static func parseLegacyUserStatusJSON(_ data: Data) throws -> Quota {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GoogleQuotaError.parse("无法解析 Antigravity GetUserStatus")
        }
        let status = (root["userStatus"] as? [String: Any]) ?? root
        let plan = parsePlanFromUserStatus(data) ?? "AI Pro"
        guard let cascade = status["cascadeModelConfigData"] as? [String: Any],
              let configs = cascade["clientModelConfigs"] as? [[String: Any]] else {
            throw GoogleQuotaError.parse("GetUserStatus 缺少模型额度配置")
        }
        var geminiMin: (Double, Double?)?
        var claudeGptMin: (Double, Double?)?
        for config in configs {
            let label = ((config["label"] as? String) ?? (config["modelOrAlias"] as? [String: Any])?["model"] as? String ?? "").lowercased()
            guard let quotaInfo = config["quotaInfo"] as? [String: Any],
                  let fraction = normalizedRemainingFraction(quotaInfo["remainingFraction"]) else { continue }
            let reset = parseISO8601Timestamp(quotaInfo["resetTime"])
            if label.contains("gemini") {
                if geminiMin == nil || fraction < geminiMin!.0 { geminiMin = (fraction, reset) }
            } else if label.contains("claude") || label.contains("gpt") || label.contains("opus") || label.contains("sonnet") {
                if claudeGptMin == nil || fraction < claudeGptMin!.0 { claudeGptMin = (fraction, reset) }
            }
        }
        var byID: [String: Bucket] = [:]
        if let g = geminiMin {
            let used = max(0, min(100, ((1.0 - g.0) * 10000.0).rounded() / 100.0))
            byID["00_gemini"] = Bucket(limitName: "Gemini Models",
                                       primary: Window(usedPercent: used, windowDurationMins: 300, resetsAt: g.1),
                                       secondary: nil, planType: plan)
        }
        if let c = claudeGptMin {
            let used = max(0, min(100, ((1.0 - c.0) * 10000.0).rounded() / 100.0))
            byID["01_claude_gpt"] = Bucket(limitName: "Claude & GPT",
                                           primary: Window(usedPercent: used, windowDurationMins: 300, resetsAt: c.1),
                                           secondary: nil, planType: byID.isEmpty ? plan : nil)
        }
        guard !byID.isEmpty else {
            throw GoogleQuotaError.parse("未从 GetUserStatus 读取到有效额度")
        }
        return Quota(rateLimits: nil, rateLimitsByLimitId: byID)
    }
}

// MARK: - Gemini Quota Reader (Google AI Pro Web + CLI OAuth)

enum GeminiQuotaReader {
    static let usagePageURL = "https://gemini.google.com/usage"
    static let webGraphQLEndpoint = "https://gemini.google.com/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery"
    static let usageQuerySignature = "2/dWbCvkVB0X16r9NPnxifeOAAqdCqMf0xeWvau9yPy7g="
    static let oauthCredsURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".gemini/oauth_creds.json")

    static func readQuota(cookieHeader: String?, allowChromeCookies: Bool = true) throws -> Quota {
        let trimmedCookie = cookieHeader?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cookie = trimmedCookie, !cookie.isEmpty {
            return try readFromGeminiWeb(cookieHeader: cookie)
        }
        if allowChromeCookies {
            if let chromeCookie = ChromeCookieReader.readCookieHeader(forHosts: [".google.com", "google.com", "gemini.google.com", ".gemini.google.com"]) {
                return try readFromGeminiWeb(cookieHeader: chromeCookie)
            }
        }
        // Fallback to Gemini CLI OAuth (for Workspace / Code Assist Standard & Enterprise)
        return try readFromGeminiCLIOAuth()
    }

    private static func strictQueryEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    static func readFromGeminiWeb(cookieHeader: String) throws -> Quota {
        let variables = #"{"g1Request":{"entrypoints":["GEMINI_USAGE_SETTINGS_UPGRADE_BANNER"]},"workspaceRequest":{"recommendationsForSurfaceRequests":[]}}"#
        let encodedSig = strictQueryEncode(usageQuerySignature)
        let encodedVars = strictQueryEncode(variables)
        let candidateQueries = [
            "signature=\(encodedSig)&variables=\(encodedVars)",
            "query_signature=\(encodedSig)&variables=\(encodedVars)"
        ]
        var lastStatus = 0
        for queryString in candidateQueries {
            guard let url = URL(string: "\(webGraphQLEndpoint)?\(queryString)") else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            req.setValue("https://gemini.google.com/usage", forHTTPHeaderField: "Referer")
            req.setValue("https://gemini.google.com", forHTTPHeaderField: "Origin")
            req.setValue("1", forHTTPHeaderField: "X-Same-Domain")
            req.setValue("*/*", forHTTPHeaderField: "Accept")
            req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
                         forHTTPHeaderField: "User-Agent")

            let (data, resp) = try synchronousHTTPRequest(req, timeout: 15)
            lastStatus = resp.statusCode
            if resp.statusCode == 401 || resp.statusCode == 403 {
                throw GoogleQuotaError.missingAuth("Gemini Cookie 已失效，请在 Chrome 中确认已登录 gemini.google.com")
            }
            if (200..<300).contains(resp.statusCode) {
                return try parseGeminiWebUsageJSON(data)
            }
            if resp.statusCode != 400 {
                break
            }
        }
        throw GoogleQuotaError.network("Gemini 网页接口返回 HTTP \(lastStatus)（Google 可能更新了查询签名）")
    }

    /// Extracts all top-level JSON objects from plain JSON, XSSI-prefixed JSON, NDJSON,
    /// Boq length-prefixed chunks, or Relay `multipart/mixed` incremental responses.
    static func extractJSONObjects(from data: Data) -> [[String: Any]] {
        let cleaned = stripGoogleXSSIPrefix(data)
        if let obj = try? JSONSerialization.jsonObject(with: cleaned) as? [String: Any] {
            return [obj]
        }
        guard let text = String(data: cleaned, encoding: .utf8), !text.isEmpty else { return [] }
        var objects: [[String: Any]] = []

        // Scan balanced `{ ... }` top-level JSON blocks while respecting string escapes.
        let bytes = Array(text.utf8)
        var depth = 0
        var inString = false
        var escaped = false
        var startIndex: Int?

        for idx in 0..<bytes.count {
            let b = bytes[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if b == 0x5C { // \
                    escaped = true
                } else if b == 0x22 { // "
                    inString = false
                }
                continue
            }
            if b == 0x22 { // "
                inString = true
            } else if b == 0x7B { // {
                if depth == 0 { startIndex = idx }
                depth += 1
            } else if b == 0x7D { // }
                if depth > 0 {
                    depth -= 1
                    if depth == 0, let start = startIndex {
                        let slice = Data(bytes[start...idx])
                        if let obj = try? JSONSerialization.jsonObject(with: slice) as? [String: Any] {
                            objects.append(obj)
                        }
                        startIndex = nil
                    }
                }
            }
        }
        return objects
    }

    /// Recursively locates the `getUsageInfo` dictionary (or any dict containing a `pools` array)
    /// across nested Relay / GraphQL response chunks.
    private static func findUsageInfoDict(in node: Any) -> [String: Any]? {
        if let dict = node as? [String: Any] {
            if let info = dict["getUsageInfo"] as? [String: Any],
               let pools = info["pools"] as? [[String: Any]], !pools.isEmpty {
                return info
            }
            if let pools = dict["pools"] as? [[String: Any]], !pools.isEmpty,
               pools.contains(where: { $0["percentageUsed"] != nil || $0["pctUsed"] != nil || $0["pct_used"] != nil || $0["gxu"] != nil }) {
                return dict
            }
            for value in dict.values {
                if let found = findUsageInfoDict(in: value) { return found }
            }
        } else if let array = node as? [Any] {
            for item in array {
                if let found = findUsageInfoDict(in: item) { return found }
            }
        }
        return nil
    }

    static func parseGeminiWebUsageJSON(_ data: Data) throws -> Quota {
        if let text = String(data: data, encoding: .utf8) {
            let head = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(512).lowercased()
            if head.hasPrefix("<!doctype html") || head.hasPrefix("<html") || head.contains("accounts.google.com") {
                throw GoogleQuotaError.missingAuth("Gemini 返回了登录页，请在 Chrome 中确认已登录 gemini.google.com 或手动粘贴 Cookie")
            }
        }

        let objects = extractJSONObjects(from: data)
        guard !objects.isEmpty else {
            throw GoogleQuotaError.parse("无法解析 Gemini 网页额度数据（返回内容非 JSON，请确认 Chrome 已登录）")
        }

        var usageInfo: [String: Any]?
        for obj in objects {
            if let found = findUsageInfoDict(in: obj) {
                usageInfo = found
                break
            }
        }

        guard let usageInfo, let pools = usageInfo["pools"] as? [[String: Any]], !pools.isEmpty else {
            for obj in objects {
                if let errors = obj["errors"] as? [[String: Any]],
                   let msg = errors.first?["message"] as? String, !msg.isEmpty {
                    let snippet = String(msg.prefix(80))
                    throw GoogleQuotaError.parse("Gemini 接口报错：\(snippet)")
                }
            }
            throw GoogleQuotaError.parse("Gemini 返回数据中未包含额度池（请确认 Cookie 有效且已登录）")
        }

        var fiveHour: Window?
        var weekly: Window?
        var otherWindows: [Window] = []

        for pool in pools {
            let poolType = (pool["type"] as? String)
                ?? (pool["poolType"] as? String)
                ?? (pool["budgetPoolType"] as? String)
                ?? (pool["id"] as? String)
                ?? ""
            let gxu = pool["gxu"] as? [String: Any]
            let rawUsed = pool["percentageUsed"] ?? pool["pctUsed"] ?? pool["pct_used"] ?? gxu?["percentageUsed"]
            guard let usedFraction = normalizedRemainingFraction(rawUsed) else { continue }
            let usedPercent = max(0, min(100, (usedFraction * 10000.0).rounded() / 100.0))
            let reset = parseISO8601Timestamp(
                gxu?["windowRefreshesAt"] ?? gxu?["window_refreshes_at"]
                ?? pool["windowRefreshesAt"] ?? pool["window_refreshes_at"] ?? pool["resetTime"]
            )
            let upper = poolType.uppercased()
            if upper.contains("FIVE_HOURLY") || upper.contains("5H") {
                fiveHour = Window(usedPercent: usedPercent, windowDurationMins: 300, resetsAt: reset)
            } else if upper.contains("WEEKLY") || upper.contains("7D") {
                weekly = Window(usedPercent: usedPercent, windowDurationMins: 10080, resetsAt: reset)
            } else {
                otherWindows.append(Window(usedPercent: usedPercent, windowDurationMins: inferWindowMinutes(from: poolType), resetsAt: reset))
            }
        }

        let primary = fiveHour ?? otherWindows.first
        let secondary = weekly ?? (fiveHour == nil ? otherWindows.dropFirst().first : otherWindows.first)
        guard primary != nil || secondary != nil else {
            throw GoogleQuotaError.parse("Gemini 账号暂无可展示的额度窗口")
        }

        let tierRaw = (usageInfo["subscriptionTier"] as? String)
            ?? (usageInfo["userTier"] as? String)
            ?? ((usageInfo["plan"] as? [String: Any])?["name"] as? String)
            ?? "AI Pro"
        let planLabel = formatGooglePlanLabel(tierRaw)
        let bucket = Bucket(limitName: "Gemini", primary: primary, secondary: secondary, planType: planLabel)
        return Quota(rateLimits: nil, rateLimitsByLimitId: ["gemini": bucket])
    }

    private static func extractGeminiCLIOAuthClient() -> (id: String, secret: String)? {
        let env = ProcessInfo.processInfo.environment
        if let id = env["GEMINI_OAUTH_CLIENT_ID"], let secret = env["GEMINI_OAUTH_CLIENT_SECRET"], !id.isEmpty, !secret.isEmpty {
            return (id, secret)
        }
        let roots = [
            "/opt/homebrew/opt/gemini-cli/libexec/lib/node_modules/@google/gemini-cli/node_modules/@google/gemini-cli-core/dist/src/code_assist/oauth2.js",
            "/usr/local/opt/gemini-cli/libexec/lib/node_modules/@google/gemini-cli/node_modules/@google/gemini-cli-core/dist/src/code_assist/oauth2.js"
        ]
        for path in roots where FileManager.default.fileExists(atPath: path) {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            func extract(_ key: String) -> String? {
                let pattern = key + #"\s*=\s*['\"]([^'\"]+)['\"]"#
                guard let regex = try? NSRegularExpression(pattern: pattern),
                      let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                      let range = Range(match.range(at: 1), in: text) else { return nil }
                return String(text[range])
            }
            if let id = extract("OAUTH_CLIENT_ID"), let secret = extract("OAUTH_CLIENT_SECRET") {
                return (id, secret)
            }
        }
        return nil
    }

    private static func refreshGeminiAccessToken(refreshToken: String) -> String? {
        guard let client = extractGeminiCLIOAuthClient(),
              let url = URL(string: "https://oauth2.googleapis.com/token") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var components = URLComponents()
        components.queryItems = [
            URLQueryItem(name: "client_id", value: client.id),
            URLQueryItem(name: "client_secret", value: client.secret),
            URLQueryItem(name: "refresh_token", value: refreshToken),
            URLQueryItem(name: "grant_type", value: "refresh_token")
        ]
        req.httpBody = components.percentEncodedQuery?.data(using: .utf8)
        guard let (data, resp) = try? synchronousHTTPRequest(req, timeout: 10),
              (200..<300).contains(resp.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let newToken = json["access_token"] as? String, !newToken.isEmpty else { return nil }
        return newToken
    }

    static func readFromGeminiCLIOAuth() throws -> Quota {
        guard FileManager.default.fileExists(atPath: oauthCredsURL.path),
              let credData = try? Data(contentsOf: oauthCredsURL),
              let creds = try? JSONSerialization.jsonObject(with: credData) as? [String: Any],
              var accessToken = creds["access_token"] as? String, !accessToken.isEmpty else {
            throw GoogleQuotaError.missingAuth("请在「设置」中配置 Google Cookie（用于 Gemini / Colab），或登录 Gemini CLI")
        }
        if let expiry = parseISO8601Timestamp(creds["expiry_date"] ?? creds["expiry"]),
           expiry < Date().timeIntervalSince1970 + 60,
           let refreshToken = creds["refresh_token"] as? String, !refreshToken.isEmpty,
           let refreshed = refreshGeminiAccessToken(refreshToken: refreshToken) {
            accessToken = refreshed
        }

        // 1. loadCodeAssist for project & tier
        var loadReq = URLRequest(url: URL(string: "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")!)
        loadReq.httpMethod = "POST"
        loadReq.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        loadReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        loadReq.httpBody = Data(#"{"metadata":{"ideType":"GEMINI_CLI","pluginType":"GEMINI"}}"#.utf8)

        var projectID: String?
        var planLabel: String? = "Gemini"
        var sawUnsupportedClient = false

        if let (loadData, loadResp) = try? synchronousHTTPRequest(loadReq, timeout: 10),
           (200..<300).contains(loadResp.statusCode),
           let loadJSON = try? JSONSerialization.jsonObject(with: loadData) as? [String: Any] {
            projectID = loadJSON["cloudaicompanionProject"] as? String
            if let paid = loadJSON["paidTier"] as? [String: Any], let name = paid["name"] as? String, !name.isEmpty {
                planLabel = formatGooglePlanLabel(name)
            } else if let current = loadJSON["currentTier"] as? [String: Any], let name = current["name"] as? String, !name.isEmpty {
                planLabel = formatGooglePlanLabel(name)
            } else if let ineligible = loadJSON["ineligibleTiers"] as? [[String: Any]],
                      ineligible.contains(where: { ($0["reasonCode"] as? String) == "UNSUPPORTED_CLIENT" }) {
                sawUnsupportedClient = true
            }
        }

        // 2. retrieveUserQuota
        var quotaReq = URLRequest(url: URL(string: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota")!)
        quotaReq.httpMethod = "POST"
        quotaReq.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        quotaReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let bodyObj: [String: Any] = projectID.map { ["project": $0] } ?? [:]
        quotaReq.httpBody = try? JSONSerialization.data(withJSONObject: bodyObj)

        let (data, resp) = try synchronousHTTPRequest(quotaReq, timeout: 12)
        if resp.statusCode == 403 && sawUnsupportedClient {
            throw GoogleQuotaError.consumerTierMigrated
        }
        if resp.statusCode == 401 || resp.statusCode == 403 {
            throw GoogleQuotaError.missingAuth("Gemini CLI 凭证已过期或无权限，请在设置中配置 Google Cookie 或重新登录")
        }
        guard (200..<300).contains(resp.statusCode) else {
            throw GoogleQuotaError.network("Gemini Quota 接口返回 HTTP \(resp.statusCode)")
        }
        return try parseGeminiCLIRetrieveQuotaJSON(data, plan: planLabel)
    }

    static func parseGeminiCLIRetrieveQuotaJSON(_ data: Data, plan: String? = "Gemini") throws -> Quota {
        guard let root = try? JSONSerialization.jsonObject(with: stripGoogleXSSIPrefix(data)) as? [String: Any],
              let buckets = root["buckets"] as? [[String: Any]], !buckets.isEmpty else {
            throw GoogleQuotaError.parse("Gemini CLI 未返回额度桶数据")
        }
        var proMin: (Double, Double?)?
        var flashMin: (Double, Double?)?
        for item in buckets {
            let modelID = (item["modelId"] as? String ?? "").lowercased()
            guard let fraction = normalizedRemainingFraction(item["remainingFraction"]) else { continue }
            let reset = parseISO8601Timestamp(item["resetTime"])
            if modelID.contains("pro") {
                if proMin == nil || fraction < proMin!.0 { proMin = (fraction, reset) }
            } else if modelID.contains("flash") {
                if flashMin == nil || fraction < flashMin!.0 { flashMin = (fraction, reset) }
            }
        }
        var byID: [String: Bucket] = [:]
        if let pro = proMin {
            let used = max(0, min(100, ((1.0 - pro.0) * 10000.0).rounded() / 100.0))
            byID["00_pro"] = Bucket(limitName: "Gemini Pro",
                                    primary: Window(usedPercent: used, windowDurationMins: 1440, resetsAt: pro.1),
                                    secondary: nil, planType: plan)
        }
        if let flash = flashMin {
            let used = max(0, min(100, ((1.0 - flash.0) * 10000.0).rounded() / 100.0))
            byID["01_flash"] = Bucket(limitName: "Gemini Flash",
                                      primary: Window(usedPercent: used, windowDurationMins: 1440, resetsAt: flash.1),
                                      secondary: nil, planType: byID.isEmpty ? plan : nil)
        }
        guard !byID.isEmpty else {
            throw GoogleQuotaError.parse("Gemini CLI 响应中无 Pro/Flash 模型额度")
        }
        return Quota(rateLimits: nil, rateLimitsByLimitId: byID)
    }

    static func formatGooglePlanLabel(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("ultra") { return "AI Ultra" }
        if lower.contains("ai_pro") || lower.contains("ai pro") || lower.contains("pro") { return "AI Pro" }
        if lower.contains("enterprise") { return "Enterprise" }
        if lower.contains("standard") { return "Standard" }
        if lower.contains("workspace") { return "Workspace" }
        if lower.contains("free") { return "Free" }
        return raw
    }
}

// MARK: - Google Colab Quota Reader

enum ColabQuotaReader {
    static let ccuEndpoint = "https://colab.research.google.com/tun/m/ccu-info"
    static let installCommand = "uv tool install google-colab-cli && colab auth"
    static let defaultBaselineUnits: Double = 100.0 // Google AI Pro / Colab Pro monthly allocation

    static func colabExecutable() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/bin/colab",
            "/opt/homebrew/bin/colab",
            "/usr/local/bin/colab"
        ]
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return found
        }
        return executable(named: "colab")
    }

    static func readQuota(cookieHeader: String?, baselineUnits: Double = defaultBaselineUnits, allowChromeCookies: Bool = true) throws -> ColabQuota {
        var lastError: Error?

        // 1. Prefer `colab usage` CLI if installed
        if let colabPath = colabExecutable() {
            do {
                let output = try runExecutable(path: colabPath, arguments: ["usage"], timeout: 15)
                return try parseColabCLIUsageOutput(output, baselineUnits: baselineUnits)
            } catch {
                lastError = error
            }
        }

        // 2. Try direct GET https://colab.research.google.com/tun/m/ccu-info with Cookie (manual or Chrome)
        let manualCookie = cookieHeader?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCookie: String? = (manualCookie?.isEmpty == false)
            ? manualCookie
            : (allowChromeCookies ? ChromeCookieReader.readCookieHeader(forHosts: [".google.com", "google.com", "colab.research.google.com", ".colab.research.google.com"]) : nil)
        if let cookie = effectiveCookie, !cookie.isEmpty {
            do {
                return try readFromColabWeb(cookieHeader: cookie, baselineUnits: baselineUnits)
            } catch {
                lastError = error
            }
        }

        // 3. Try gcloud application-default access token if available
        if let gcloud = executable(named: "gcloud"),
           let token = try? runExecutable(path: gcloud, arguments: ["auth", "application-default", "print-access-token"], timeout: 5)
                .trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            do {
                return try readFromColabBearer(accessToken: token, baselineUnits: baselineUnits)
            } catch {
                lastError = error
            }
        }

        if let lastError { throw lastError }
        throw GoogleQuotaError.missingAuth("请安装 colab CLI 登录，或在「设置」中填写 Google Cookie 以查看 Colab 算力单元")
    }

    private static func runExecutable(path: String, arguments: [String], timeout: TimeInterval) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        process.environment = env
        try process.run()
        let timeoutTask = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timeoutTask)
        defer { timeoutTask.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw GoogleQuotaError.network("colab 命令执行失败，请检查登录状态")
        }
        return text
    }

    private static func readFromColabWeb(cookieHeader: String, baselineUnits: Double) throws -> ColabQuota {
        var req = URLRequest(url: URL(string: ccuEndpoint)!)
        req.httpMethod = "GET"
        req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        req.setValue("https://colab.research.google.com/", forHTTPHeaderField: "Referer")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        let (data, resp) = try synchronousHTTPRequest(req, timeout: 12)
        if resp.statusCode == 401 || resp.statusCode == 403 {
            throw GoogleQuotaError.missingAuth("Colab Cookie 已失效，请在设置中更新 Google Cookie")
        }
        guard (200..<300).contains(resp.statusCode) else {
            throw GoogleQuotaError.network("Colab 接口返回 HTTP \(resp.statusCode)")
        }
        return try parseColabCCUInfoJSON(data, baselineUnits: baselineUnits, sourceLabel: "Colab Web")
    }

    private static func readFromColabBearer(accessToken: String, baselineUnits: Double) throws -> ColabQuota {
        var req = URLRequest(url: URL(string: ccuEndpoint)!)
        req.httpMethod = "GET"
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try synchronousHTTPRequest(req, timeout: 12)
        guard (200..<300).contains(resp.statusCode) else {
            throw GoogleQuotaError.network("Colab 接口返回 HTTP \(resp.statusCode)")
        }
        return try parseColabCCUInfoJSON(data, baselineUnits: baselineUnits, sourceLabel: "Colab OAuth")
    }

    static func parseColabCCUInfoJSON(_ data: Data, baselineUnits: Double = defaultBaselineUnits,
                                      sourceLabel: String = "Colab") throws -> ColabQuota {
        guard let root = try? JSONSerialization.jsonObject(with: stripGoogleXSSIPrefix(data)) as? [String: Any] else {
            throw GoogleQuotaError.parse("无法解析 Colab 算力余额数据")
        }
        func doubleValue(_ keys: [String]) -> Double? {
            for key in keys {
                if let val = root[key] as? Double, val.isFinite { return val }
                if let val = root[key] as? Int { return Double(val) }
                if let str = root[key] as? String, let val = Double(str), val.isFinite { return val }
            }
            return nil
        }
        func intValue(_ keys: [String]) -> Int? {
            for key in keys {
                if let val = root[key] as? Int { return val }
                if let val = root[key] as? Double, val.isFinite { return Int(val) }
                if let str = root[key] as? String, let val = Int(str) { return val }
            }
            return nil
        }

        guard let balance = doubleValue(["currentBalance", "current_balance", "balance"]) else {
            throw GoogleQuotaError.parse("Colab 响应中缺少 currentBalance 字段")
        }
        let rate = doubleValue(["consumptionRateHourly", "consumption_rate_hourly", "usageRate", "rate"]) ?? 0.0
        let assignments = intValue(["assignmentsCount", "assignments_count", "activeAssignments"]) ?? 0
        let rawTier = (root["subscriptionTier"] as? String) ?? (root["subscription_tier"] as? String)
        let tier = rawTier.map { formatColabTier($0) }
        let effectiveBaseline = balance > baselineUnits ? ceil(balance / 100.0) * 100.0 : baselineUnits
        return ColabQuota(currentBalance: max(0, balance),
                          consumptionRateHourly: max(0, rate),
                          activeAssignments: max(0, assignments),
                          subscriptionTier: tier,
                          baselineUnits: effectiveBaseline,
                          sourceLabel: sourceLabel)
    }

    static func parseColabCLIUsageOutput(_ text: String, baselineUnits: Double = defaultBaselineUnits) throws -> ColabQuota {
        func matchDouble(_ pattern: String) -> Double? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { return nil }
            return Double(text[range].replacingOccurrences(of: ",", with: ""))
        }
        guard let balance = matchDouble(#"Current\s+balance:\s*([0-9][0-9,\.]*)"#) else {
            throw GoogleQuotaError.parse("无法解析 colab usage 输出")
        }
        let rate = matchDouble(#"Usage\s+rate:\s*([0-9][0-9,\.]*)"#) ?? 0.0
        let assignments = Int(matchDouble(#"Active\s+assignments:\s*([0-9]+)"#) ?? 0)
        let effectiveBaseline = balance > baselineUnits ? ceil(balance / 100.0) * 100.0 : baselineUnits
        return ColabQuota(currentBalance: max(0, balance),
                          consumptionRateHourly: max(0, rate),
                          activeAssignments: max(0, assignments),
                          subscriptionTier: "AI Pro",
                          baselineUnits: effectiveBaseline,
                          sourceLabel: "Colab CLI")
    }

    static func formatColabTier(_ raw: String) -> String {
        let upper = raw.uppercased()
        if upper.contains("ULTRA") { return "AI Ultra" }
        if upper.contains("PRO_PLUS") || upper.contains("PRO+") { return "Pro+" }
        if upper.contains("PRO") { return "AI Pro" }
        if upper.contains("FREE") { return "Free" }
        return raw
    }
}

// MARK: - Quota Helpers for Multi-Bucket Status Bar Summary

extension Quota {
    /// Returns the most constrained (lowest remaining %) 5h and 1w windows across all buckets
    /// so Antigravity's multi-group summary displays the tightest limits in the menu bar.
    var constrainedStatusBarTitle: String {
        let allWindows = buckets.flatMap { $0.1.windows }
        guard !allWindows.isEmpty else { return "额度暂无" }
        if buckets.count <= 1 {
            return statusBarTitle
        }
        let fiveHour = allWindows.filter { $0.windowDurationMins == 300 }.min { $0.remaining < $1.remaining }
        let weekly = allWindows.filter { $0.windowDurationMins == 10080 }.min { $0.remaining < $1.remaining }
        let chosen = [fiveHour, weekly].compactMap { $0 }
        if !chosen.isEmpty {
            if chosen.count == 1 {
                return "\(chosen[0].shortLabel)\n\(chosen[0].remaining)%"
            }
            return chosen.map { "\($0.shortLabel): \($0.remaining)%" }.joined(separator: "\n")
        }
        let tightest = allWindows.min { $0.remaining < $1.remaining }!
        return "\(tightest.shortLabel)\n\(tightest.remaining)%"
    }

    /// Formats status bar title for a single Antigravity model group (Gemini vs Claude/GPT).
    func antigravityStatusBarTitle(for group: AntigravityStatusBarGroup) -> String {
        guard !buckets.isEmpty else { return "额度暂无" }
        let matched: Bucket?
        switch group {
        case .gemini:
            matched = buckets.first { id, bucket in
                let text = (id + " " + (bucket.limitName ?? "")).lowercased()
                return text.contains("gemini")
            }?.1 ?? buckets.first?.1
        case .other:
            matched = buckets.first { id, bucket in
                let text = (id + " " + (bucket.limitName ?? "")).lowercased()
                return text.contains("claude") || text.contains("gpt") || text.contains("3p") || text.contains("other")
            }?.1 ?? (buckets.count > 1 ? buckets[1].1 : buckets.first?.1)
        }
        guard let windows = matched?.windows, !windows.isEmpty else { return "额度暂无" }
        if windows.count == 1 {
            return "\(windows[0].shortLabel)\n\(windows[0].remaining)%"
        }
        return windows.map { "\($0.shortLabel): \($0.remaining)%" }.joined(separator: "\n")
    }
}

// MARK: - Self Tests

enum GoogleAIQuotaSelfTest {
    static func run() throws {
        // 1. Antigravity RetrieveUserQuotaSummary (including proto3 omitted 0 remainingFraction)
        let agyJSON = #"""
        {
          "groups": [
            {
              "displayName": "Gemini Models",
              "buckets": [
                {"bucketId": "gemini-5h", "displayName": "5-hour", "remaining": {"remainingFraction": 0.88}, "resetTime": "2026-11-30T08:00:00Z"},
                {"bucketId": "gemini-weekly", "displayName": "Weekly", "remaining": {"remainingFraction": 0.62}, "resetTime": "2026-12-05T08:00:00Z"}
              ]
            },
            {
              "displayName": "Claude and GPT models",
              "buckets": [
                {"bucketId": "3p-5h", "displayName": "5-hour", "remainingFraction": 0.45, "resetTime": "2026-11-30T07:00:00Z"},
                {"bucketId": "3p-weekly", "displayName": "Weekly", "resetTime": "2026-12-04T08:00:00Z"}
              ]
            }
          ]
        }
        """#
        let agyQuota = try AntigravityQuotaReader.parseQuotaSummaryJSON(Data(agyJSON.utf8), defaultPlan: "AI Pro")
        precondition(agyQuota.buckets.count == 2)
        precondition(agyQuota.buckets[0].1.limitName == "Gemini Models")
        precondition(agyQuota.buckets[0].1.planType == "AI Pro")
        precondition(agyQuota.buckets[0].1.primary?.remaining == 88)
        precondition(agyQuota.buckets[0].1.secondary?.remaining == 62)
        precondition(agyQuota.buckets[1].1.primary?.remaining == 45)
        precondition(agyQuota.buckets[1].1.secondary?.remaining == 0, "Omitted proto3 remainingFraction with resetTime must parse as 0%")
        precondition(agyQuota.constrainedStatusBarTitle == "5h: 45%\n1w: 0%", "Multi-group bar title must show tightest 5h and 1w windows")
        precondition(agyQuota.antigravityStatusBarTitle(for: .gemini) == "5h: 88%\n1w: 62%")
        precondition(agyQuota.antigravityStatusBarTitle(for: .other) == "5h: 45%\n1w: 0%")

        // 2. Gemini Web GraphQL (with Google XSSI prefix)
        let geminiWebJSON = ")]}'\n" + #"""
        {
          "data": {
            "viewer": {
              "rpcs": {
                "getUsageInfo": {
                  "subscriptionTier": "GOOGLE_ONE_AI_PRO",
                  "pools": [
                    {"type": "GXU_FIVE_HOURLY", "percentageUsed": 0.12, "gxu": {"windowRefreshesAt": "2026-11-30T09:00:00Z"}},
                    {"type": "GXU_WEEKLY", "percentageUsed": 0.25, "gxu": {"windowRefreshesAt": "2026-12-06T09:00:00Z"}}
                  ]
                }
              }
            }
          }
        }
        """#
        let geminiQuota = try GeminiQuotaReader.parseGeminiWebUsageJSON(Data(geminiWebJSON.utf8))
        precondition(geminiQuota.buckets.count == 1)
        precondition(geminiQuota.buckets[0].1.planType == "AI Pro")
        precondition(geminiQuota.statusBarTitle == "5h: 88%\n1w: 75%")

        // 3. Gemini CLI retrieveUserQuota
        let geminiCLIJSON = #"""
        {
          "buckets": [
            {"modelId": "gemini-3-pro-preview", "remainingFraction": 0.76, "resetTime": "2026-11-30T22:00:00Z"},
            {"modelId": "gemini-3-flash-preview", "remainingFraction": 0.91, "resetTime": "2026-11-30T22:00:00Z"}
          ]
        }
        """#
        let cliQuota = try GeminiQuotaReader.parseGeminiCLIRetrieveQuotaJSON(Data(geminiCLIJSON.utf8), plan: "Standard")
        precondition(cliQuota.buckets.count == 2)
        precondition(cliQuota.buckets[0].1.primary?.remaining == 76)
        precondition(cliQuota.buckets[1].1.primary?.remaining == 91)

        // 4. Colab ccu-info JSON (with XSSI prefix)
        let colabJSON = ")]}'\n" + #"{"currentBalance": 84.5, "consumptionRateHourly": 1.96, "assignmentsCount": 1, "subscriptionTier": "SUBSCRIPTION_TIER_PRO"}"#
        let colab = try ColabQuotaReader.parseColabCCUInfoJSON(Data(colabJSON.utf8), baselineUnits: 100)
        precondition(abs(colab.currentBalance - 84.5) < 0.001)
        precondition(abs(colab.consumptionRateHourly - 1.96) < 0.001)
        precondition(colab.activeAssignments == 1)
        precondition(colab.remainingPercent == 84)
        precondition(colab.subscriptionTier == "AI Pro")

        // 5. Colab CLI output
        let colabText = """
        Current balance: 92.40 compute units
        Usage rate: 0.00/hr
        Active assignments: 0
        """
        let colabFromCLI = try ColabQuotaReader.parseColabCLIUsageOutput(colabText, baselineUnits: 100)
        precondition(abs(colabFromCLI.currentBalance - 92.40) < 0.001)
        precondition(colabFromCLI.activeAssignments == 0)
        precondition(colabFromCLI.remainingPercent == 92)

        // 6. Flag extraction helper
        precondition(AntigravityQuotaReader.extractFlag("--csrf_token", from: "language_server --csrf_token abc-123 --extension_server_port=8443") == "abc-123")
        precondition(AntigravityQuotaReader.extractFlag("--extension_server_port", from: "language_server --csrf_token abc-123 --extension_server_port=8443") == "8443")

        // 7. Chrome v10 AES-128-CBC cookie decryption (both legacy <24 and Chrome 130+ >=24 host-hash prefix)
        let key = ChromeCookieReader.deriveKey(password: "test-chrome-safe-storage")!
        let sampleValue = "sample-sid-value-12345"
        let legacyCipher = ChromeCookieReader.encryptForSelfTest(plaintext: Data(sampleValue.utf8), key: key)!
        precondition(ChromeCookieReader.decryptV10Cookie(legacyCipher, key: key, stripHostHash: false) == sampleValue)
        let v24Plain = Data(repeating: 0xAB, count: 32) + Data(sampleValue.utf8)
        let v24Cipher = ChromeCookieReader.encryptForSelfTest(plaintext: v24Plain, key: key)!
        precondition(ChromeCookieReader.decryptV10Cookie(v24Cipher, key: key, stripHostHash: true) == sampleValue)

        // 8. Gemini Web Relay multipart/incremental response parsing
        let multipartRelay = """
        ---\r
        Content-Type: application/json; charset=utf-8\r
        \r
        {"data":{"viewer":{"id":"123"}},"hasNext":true}\r
        ---\r
        Content-Type: application/json; charset=utf-8\r
        \r
        {"incremental":[{"data":{"getUsageInfo":{"subscriptionTier":"GOOGLE_ONE_AI_PRO","pools":[{"type":"GXU_FIVE_HOURLY","percentageUsed":0.30,"gxu":{"windowRefreshesAt":"2026-11-30T12:51:00Z"}},{"type":"GXU_WEEKLY","percentageUsed":0.09,"gxu":{"windowRefreshesAt":"2026-12-01T10:51:00Z"}}]}}}],"hasNext":false}\r
        -----\r
        """
        let multipartQuota = try GeminiQuotaReader.parseGeminiWebUsageJSON(Data(multipartRelay.utf8))
        precondition(multipartQuota.statusBarTitle == "5h: 70%\n1w: 91%")

        // 9. Antigravity local SQLite + Protobuf token usage & USD pricing
        try AntigravityTokenUsageReader.selfTest()

        // 10. Google Flow & Flow Music credit parsers
        try GoogleFlowQuotaSelfTest.run()
    }
}

// MARK: - Read-Only Chrome Cookie Reader (macOS)

enum ChromeCookieReader {
    private static let lock = NSLock()
    private static var cachedKey: Data?
    private static var keychainAttempted = false

    static func deriveKey(password: String) -> Data? {
        let passwordBytes = Array(password.utf8)
        let saltBytes = Array("saltysalt".utf8)
        var derived = [UInt8](repeating: 0, count: 16)
        let status = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2),
            passwordBytes, passwordBytes.count,
            saltBytes, saltBytes.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
            1003,
            &derived, derived.count
        )
        guard status == kCCSuccess else { return nil }
        return Data(derived)
    }

    private static func chromeAESKey() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if let cachedKey { return cachedKey }
        if keychainAttempted { return nil }
        keychainAttempted = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Chrome Safe Storage",
            kSecAttrAccount as String: "Chrome",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let password = String(data: data, encoding: .utf8),
              let key = deriveKey(password: password) else {
            return nil
        }
        cachedKey = key
        return key
    }

    static func decryptV10Cookie(_ encrypted: Data, key: Data, stripHostHash: Bool) -> String? {
        guard encrypted.count > 3,
              encrypted.prefix(3) == Data("v10".utf8) || encrypted.prefix(3) == Data("v11".utf8) else {
            return nil
        }
        let ciphertext = Data(encrypted.dropFirst(3))
        let iv = Data(repeating: 0x20, count: 16)
        var outLength = 0
        var outBuffer = [UInt8](repeating: 0, count: ciphertext.count + kCCBlockSizeAES128)
        let status = key.withUnsafeBytes { keyPtr in
            iv.withUnsafeBytes { ivPtr in
                ciphertext.withUnsafeBytes { dataPtr in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyPtr.baseAddress, key.count,
                        ivPtr.baseAddress,
                        dataPtr.baseAddress, ciphertext.count,
                        &outBuffer, outBuffer.count,
                        &outLength
                    )
                }
            }
        }
        guard status == kCCSuccess, outLength > 0 else { return nil }
        var plain = Data(outBuffer.prefix(outLength))
        if stripHostHash, plain.count >= 32 {
            plain = plain.dropFirst(32)
        }
        return String(data: plain, encoding: .utf8)
    }

    static func encryptForSelfTest(plaintext: Data, key: Data) -> Data? {
        let iv = Data(repeating: 0x20, count: 16)
        var outLength = 0
        var outBuffer = [UInt8](repeating: 0, count: plaintext.count + kCCBlockSizeAES128)
        let status = key.withUnsafeBytes { keyPtr in
            iv.withUnsafeBytes { ivPtr in
                plaintext.withUnsafeBytes { dataPtr in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyPtr.baseAddress, key.count,
                        ivPtr.baseAddress,
                        dataPtr.baseAddress, plaintext.count,
                        &outBuffer, outBuffer.count,
                        &outLength
                    )
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return Data("v10".utf8) + Data(outBuffer.prefix(outLength))
    }

    private static func chromeProfileCookiePaths() -> [URL] {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/Chrome")
        guard let entries = try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return []
        }
        var profiles: [URL] = []
        let defaultURL = base.appendingPathComponent("Default/Cookies")
        if FileManager.default.fileExists(atPath: defaultURL.path) { profiles.append(defaultURL) }
        let extras = entries
            .filter { $0.lastPathComponent.hasPrefix("Profile ") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { $0.appendingPathComponent("Cookies") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        profiles.append(contentsOf: extras)
        return profiles
    }

    static func readCookieHeader(forHosts hosts: [String], requireGoogleSession: Bool = true) -> String? {
        guard let cookies = readCookies(forHosts: hosts, requireGoogleSession: requireGoogleSession) else { return nil }
        return cookies.keys.sorted().map { "\($0)=\(cookies[$0]!)" }.joined(separator: "; ")
    }

    static func readCookies(forHosts hosts: [String], requireGoogleSession: Bool = true, requiredCookiePrefix: String? = nil) -> [String: String]? {
        let paths = chromeProfileCookiePaths()
        guard !paths.isEmpty, let key = chromeAESKey() else { return nil }
        for cookieDB in paths {
            if let cookies = readCookies(from: cookieDB, key: key, hosts: hosts, requireGoogleSession: requireGoogleSession, requiredCookiePrefix: requiredCookiePrefix) {
                return cookies
            }
        }
        return nil
    }

    private static func readCookies(from dbURL: URL, key: Data, hosts: [String], requireGoogleSession: Bool, requiredCookiePrefix: String?) -> [String: String]? {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ai-subscription-bar-chrome-\(UUID().uuidString)")
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { return nil }
        defer { try? fm.removeItem(at: tempDir) }

        let copiedDB = tempDir.appendingPathComponent("Cookies")
        do { try fm.copyItem(at: dbURL, to: copiedDB) } catch { return nil }
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: dbURL.path + suffix)
            if fm.fileExists(atPath: sidecar.path) {
                try? fm.copyItem(at: sidecar, to: URL(fileURLWithPath: copiedDB.path + suffix))
            }
        }

        var db: OpaquePointer?
        guard sqlite3_open_v2(copiedDB.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }

        // Chrome 130+ (DB version >= 24) prepends a 32-byte SHA-256 host hash inside encrypted_value.
        var dbVersion = 0
        var metaStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = 'version'", -1, &metaStmt, nil) == SQLITE_OK {
            if sqlite3_step(metaStmt) == SQLITE_ROW, let cStr = sqlite3_column_text(metaStmt, 0) {
                dbVersion = Int(String(cString: cStr)) ?? 0
            }
        }
        sqlite3_finalize(metaStmt)
        let stripHostHash = dbVersion >= 24

        let placeholders = hosts.map { _ in "?" }.joined(separator: ",")
        let sql = "SELECT name, value, encrypted_value, host_key FROM cookies WHERE host_key IN (\(placeholders))"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, host) in hosts.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 1), host, -1, transient)
        }

        var cookies: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let namePtr = sqlite3_column_text(stmt, 0) else { continue }
            let name = String(cString: namePtr)
            var decoded: String?
            if let valPtr = sqlite3_column_text(stmt, 1) {
                let plain = String(cString: valPtr)
                if !plain.isEmpty { decoded = plain }
            }
            if decoded == nil, let blobPtr = sqlite3_column_blob(stmt, 2) {
                let count = Int(sqlite3_column_bytes(stmt, 2))
                if count > 0 {
                    let data = Data(bytes: blobPtr, count: count)
                    decoded = decryptV10Cookie(data, key: key, stripHostHash: stripHostHash)
                }
            }
            if let decoded, !decoded.isEmpty {
                cookies[name] = decoded
            }
        }
        guard !cookies.isEmpty else { return nil }
        if requireGoogleSession {
            guard cookies["__Secure-1PSID"] != nil || cookies["SID"] != nil || cookies["SAPISID"] != nil else {
                return nil
            }
        }
        if let prefix = requiredCookiePrefix, !prefix.isEmpty {
            guard cookies.keys.contains(where: { $0 == prefix || $0.hasPrefix(prefix + ".") }) else {
                return nil
            }
        }
        return cookies
    }
}
