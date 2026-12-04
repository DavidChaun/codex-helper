import Foundation

// MARK: - Google Flow Quota Model & Reader

struct FlowQuota: Equatable {
    let remainingCredits: Int
    let resetsAt: Double?
    let baselineCredits: Int
    let subscriptionTier: String?

    var remainingPercent: Int {
        guard baselineCredits > 0 else { return 0 }
        let ratio = (Double(remainingCredits) / Double(baselineCredits)) * 100.0
        return Int(max(0, min(100, ratio)).rounded(.down))
    }

    var balanceText: String {
        "\(remainingCredits.formatted(.number)) 积分"
    }
}

enum FlowQuotaReader {
    static let pageURL = "https://flow.google.com/"
    static let batchExecuteURL = "https://flow.google.com/_/AiSandboxAngularFrontend/data/batchexecute"
    static let creditsRPCID = "nzlxg"
    static let defaultBuildLabel = "boq_labs-ai-sandbox-frontend_20261203.00_p0"

    private struct WizSession {
        let token: String
        let buildLabel: String
        let sessionID: String?
        let fetchedAt: Date
    }

    private static let lock = NSLock()
    private static var cachedSession: WizSession?
    private static let sessionTTL: TimeInterval = 900

    private static func strictQueryEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    static func readQuota(cookieHeader: String?, allowChromeCookies: Bool = true) throws -> FlowQuota {
        let manualCookie = cookieHeader?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCookie: String? = (manualCookie?.isEmpty == false)
            ? manualCookie
            : (allowChromeCookies ? ChromeCookieReader.readCookieHeader(forHosts: [".google.com", "google.com", "flow.google.com", ".flow.google.com"]) : nil)
        guard let cookie = effectiveCookie, !cookie.isEmpty else {
            throw GoogleQuotaError.missingAuth("请在 Chrome 中登录 flow.google.com 或在设置中填写 Google Cookie")
        }
        return try readFromFlowWeb(cookieHeader: cookie, retryWithFreshSession: true)
    }

    private static func fetchWizSession(cookieHeader: String, forceRefresh: Bool) throws -> WizSession {
        if !forceRefresh {
            lock.lock()
            let current = cachedSession
            lock.unlock()
            if let current, Date().timeIntervalSince(current.fetchedAt) < sessionTTL {
                return current
            }
        }
        var req = URLRequest(url: URL(string: pageURL)!)
        req.httpMethod = "GET"
        req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        req.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/158.0.0.0 Safari/537.36",
                     forHTTPHeaderField: "User-Agent")
        let (data, resp) = try synchronousHTTPRequest(req, timeout: 15)
        if resp.statusCode == 401 || resp.statusCode == 403 {
            throw GoogleQuotaError.missingAuth("Flow 登录已失效，请在 Chrome 中确认已登录 flow.google.com")
        }
        guard let html = String(data: data, encoding: .utf8),
              let extracted = extractWizSession(from: html) else {
            throw GoogleQuotaError.missingAuth("Flow 未返回有效会话，请在 Chrome 中打开 flow.google.com 确认已登录")
        }
        let session = WizSession(token: extracted.token, buildLabel: extracted.buildLabel, sessionID: extracted.sessionID, fetchedAt: Date())
        lock.lock()
        cachedSession = session
        lock.unlock()
        return session
    }

    static func extractWizSession(from html: String) -> (token: String, buildLabel: String, sessionID: String?)? {
        func match(_ key: String) -> String? {
            let pattern = "\"" + key + "\"\\s*:\\s*\"([^\"]+)\""
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let result = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  let range = Range(result.range(at: 1), in: html) else { return nil }
            return String(html[range])
        }
        guard let token = match("SNlM0e"), !token.isEmpty else { return nil }
        let buildLabel = match("cfb2h") ?? defaultBuildLabel
        let sessionID = match("FdrFJe")
        return (token, buildLabel, sessionID)
    }

    private static func readFromFlowWeb(cookieHeader: String, retryWithFreshSession: Bool) throws -> FlowQuota {
        let session = try fetchWizSession(cookieHeader: cookieHeader, forceRefresh: !retryWithFreshSession)
        var queryItems = [
            "rpcids=\(creditsRPCID)",
            "source-path=%2F",
            "bl=\(strictQueryEncode(session.buildLabel))",
            "hl=zh-CN",
            "rt=c"
        ]
        if let sid = session.sessionID, !sid.isEmpty {
            queryItems.append("f.sid=\(strictQueryEncode(sid))")
        }
        guard let url = URL(string: "\(batchExecuteURL)?\(queryItems.joined(separator: "&"))") else {
            throw GoogleQuotaError.network("Flow 接口地址无效")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        req.setValue("application/x-www-form-urlencoded;charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue("https://flow.google.com", forHTTPHeaderField: "Origin")
        req.setValue("https://flow.google.com/", forHTTPHeaderField: "Referer")
        req.setValue("1", forHTTPHeaderField: "X-Same-Domain")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/158.0.0.0 Safari/537.36",
                     forHTTPHeaderField: "User-Agent")
        let body = "f.req=%5B%5B%5B%22\(creditsRPCID)%22%2C%22%5B%5D%22%2Cnull%2C%22generic%22%5D%5D%5D&at=\(strictQueryEncode(session.token))&"
        req.httpBody = Data(body.utf8)

        let (data, resp) = try synchronousHTTPRequest(req, timeout: 15)
        if (resp.statusCode == 400 || resp.statusCode == 401), retryWithFreshSession {
            lock.lock()
            cachedSession = nil
            lock.unlock()
            return try readFromFlowWeb(cookieHeader: cookieHeader, retryWithFreshSession: false)
        }
        if resp.statusCode == 401 || resp.statusCode == 403 {
            throw GoogleQuotaError.missingAuth("Flow 登录已失效，请在 Chrome 中确认已登录 flow.google.com")
        }
        guard (200..<300).contains(resp.statusCode) else {
            throw GoogleQuotaError.network("Flow 接口返回 HTTP \(resp.statusCode)")
        }
        return try parseCreditsResponse(data)
    }

    static func parseCreditsResponse(_ data: Data) throws -> FlowQuota {
        let cleaned = stripGoogleXSSIPrefix(data)
        guard let text = String(data: cleaned, encoding: .utf8) else {
            throw GoogleQuotaError.parse("无法读取 Flow 积分响应")
        }
        var payloadString: String?
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("["),
                  let lineData = line.data(using: .utf8),
                  let outer = try? JSONSerialization.jsonObject(with: lineData) as? [Any] else { continue }
            for item in outer {
                guard let frame = item as? [Any], frame.count >= 3,
                      (frame[0] as? String) == "wrb.fr",
                      (frame[1] as? String) == creditsRPCID,
                      let inner = frame[2] as? String else { continue }
                payloadString = inner
                break
            }
            if payloadString != nil { break }
        }
        guard let payloadString,
              let payloadData = payloadString.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: payloadData) as? [Any],
              !arr.isEmpty else {
            throw GoogleQuotaError.parse("Flow 响应中未包含积分数据")
        }
        func intValue(_ raw: Any?) -> Int? {
            if let num = raw as? Int { return num }
            if let num = raw as? Double, num.isFinite { return Int(num.rounded()) }
            if let num = raw as? NSNumber { return num.intValue }
            if let str = raw as? String, let val = Int(str) { return val }
            return nil
        }
        guard let remaining = intValue(arr[0]) else {
            throw GoogleQuotaError.parse("Flow 响应中缺少积分余额字段")
        }
        var resetsAt: Double?
        if arr.count > 6, let resetArr = arr[6] as? [Any], let first = resetArr.first {
            resetsAt = parseISO8601Timestamp(first)
        }
        let baseline: Int
        let tier: String?
        if remaining > 10_500 {
            baseline = 25_000
            tier = "AI Ultra"
        } else if remaining > 1_500 {
            baseline = 10_000
            tier = "AI Ultra"
        } else {
            baseline = 1_000
            tier = "AI Pro"
        }
        return FlowQuota(remainingCredits: max(0, remaining),
                         resetsAt: resetsAt,
                         baselineCredits: baseline,
                         subscriptionTier: tier)
    }
}

// MARK: - Google Flow Music Quota Model & Reader

struct FlowMusicQuota: Equatable {
    let remainingCredits: Int
    let tokensRemaining: Int?
    let baselineCredits: Int
    let dailyFreeCredits: Int?
    let lastRefillAt: Double?
    let subscriptionTier: String?

    var remainingPercent: Int {
        guard baselineCredits > 0 else { return 0 }
        let ratio = (Double(remainingCredits) / Double(baselineCredits)) * 100.0
        return Int(max(0, min(100, ratio)).rounded(.down))
    }

    var balanceText: String {
        "\(remainingCredits.formatted(.number)) 积分"
    }
}

enum FlowMusicQuotaReader {
    static let creditsURL = "https://www.flowmusic.app/__api/billing/credits"
    static let cookieHosts = [".flowmusic.app", "www.flowmusic.app", "flowmusic.app"]
    static let authCookiePrefix = "sb-sb-auth-token"

    struct SupabaseSession: Equatable {
        let accessToken: String
        let expiresAt: Double?
    }

    static func readQuota(allowChromeCookies: Bool = true) throws -> FlowMusicQuota {
        guard allowChromeCookies else {
            throw GoogleQuotaError.missingAuth("请在设置中开启「读取 Chrome Cookie」并在 Chrome 中登录 www.flowmusic.app")
        }
        guard let cookies = ChromeCookieReader.readCookies(
            forHosts: cookieHosts,
            requireGoogleSession: false,
            requiredCookiePrefix: authCookiePrefix
        ) else {
            throw GoogleQuotaError.missingAuth("请在 Chrome 中登录 www.flowmusic.app")
        }
        guard let session = extractSupabaseSession(from: cookies) else {
            throw GoogleQuotaError.missingAuth("未能从 Chrome Cookie 解析 Flow Music 登录态，请重新登录 www.flowmusic.app")
        }
        let cookieHeader = cookies.keys.sorted().map { "\($0)=\(cookies[$0]!)" }.joined(separator: "; ")
        var req = URLRequest(url: URL(string: creditsURL)!)
        req.httpMethod = "GET"
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://www.flowmusic.app/session", forHTTPHeaderField: "Referer")
        req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/158.0.0.0 Safari/537.36",
                     forHTTPHeaderField: "User-Agent")

        let (data, resp) = try synchronousHTTPRequest(req, timeout: 15)
        if resp.statusCode == 401 || resp.statusCode == 403 {
            throw GoogleQuotaError.missingAuth("Flow Music 登录已过期，请在 Chrome 中打开 www.flowmusic.app 刷新登录")
        }
        guard (200..<300).contains(resp.statusCode) else {
            throw GoogleQuotaError.network("Flow Music 接口返回 HTTP \(resp.statusCode)")
        }
        return try parseCreditsResponse(data)
    }

    static func extractSupabaseSession(from cookies: [String: String]) -> SupabaseSession? {
        let combined: String
        if let direct = cookies[authCookiePrefix], !direct.isEmpty {
            combined = direct
        } else {
            let chunkPrefix = authCookiePrefix + "."
            let chunks = cookies.compactMap { key, value -> (Int, String)? in
                guard key.hasPrefix(chunkPrefix),
                      let index = Int(key.dropFirst(chunkPrefix.count)) else { return nil }
                return (index, value)
            }.sorted { $0.0 < $1.0 }
            guard !chunks.isEmpty else { return nil }
            combined = chunks.map(\.1).joined()
        }

        let trimmed = combined.trimmingCharacters(in: .whitespacesAndNewlines)
        let unescaped = trimmed.contains("%") ? (trimmed.removingPercentEncoding ?? trimmed) : trimmed
        let jsonData: Data
        if unescaped.hasPrefix("base64-") {
            var b64 = String(unescaped.dropFirst("base64-".count))
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            let remainder = b64.count % 4
            if remainder != 0 {
                b64 += String(repeating: "=", count: 4 - remainder)
            }
            guard let decoded = Data(base64Encoded: b64) else { return nil }
            jsonData = decoded
        } else {
            jsonData = Data(unescaped.utf8)
        }

        guard let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let accessToken = obj["access_token"] as? String,
              !accessToken.isEmpty else {
            return nil
        }
        let expiresAt: Double?
        if let num = obj["expires_at"] as? Double, num.isFinite {
            expiresAt = num
        } else if let num = obj["expires_at"] as? Int {
            expiresAt = Double(num)
        } else if let num = obj["expires_at"] as? NSNumber {
            expiresAt = num.doubleValue
        } else {
            expiresAt = nil
        }
        return SupabaseSession(accessToken: accessToken, expiresAt: expiresAt)
    }

    static func parseCreditsResponse(_ data: Data) throws -> FlowMusicQuota {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any] else {
            throw GoogleQuotaError.parse("无法读取 Flow Music 积分响应")
        }
        func intValue(_ raw: Any?) -> Int? {
            if let num = raw as? Int { return num }
            if let num = raw as? Double, num.isFinite { return Int(num.rounded()) }
            if let num = raw as? NSNumber { return Int(num.doubleValue.rounded()) }
            if let str = raw as? String, let val = Double(str), val.isFinite { return Int(val.rounded()) }
            return nil
        }
        guard let remaining = intValue(payload["credits_remaining"]) else {
            throw GoogleQuotaError.parse("Flow Music 响应中缺少 credits_remaining 字段")
        }
        let tokensRemaining = intValue(payload["tokens_remaining"])

        var refillCredits: Int?
        var refillAt: Double?
        var dailyFree: Int?
        if let transactions = root["add_token_transactions"] as? [[String: Any]] {
            for tx in transactions {
                guard let type = tx["type"] as? String else { continue }
                if type == "subscription-refill", refillCredits == nil {
                    refillCredits = intValue(tx["credits"])
                    if let created = tx["created_at"] {
                        refillAt = parseISO8601Timestamp(created)
                    }
                } else if type == "daily-free", dailyFree == nil {
                    dailyFree = intValue(tx["credits"])
                }
            }
        }

        let baseline: Int
        let tier: String?
        if let refill = refillCredits, refill > 0 {
            baseline = refill
            if refill >= 30_000 {
                tier = "Member"
            } else if refill >= 10_000 {
                tier = "Plus"
            } else if refill >= 3_000 {
                tier = "Starter"
            } else {
                tier = nil
            }
        } else if remaining > 10_500 {
            baseline = 30_000
            tier = "Member"
        } else if remaining > 3_500 {
            baseline = 10_000
            tier = "Plus"
        } else {
            baseline = 3_000
            tier = "Starter"
        }

        return FlowMusicQuota(
            remainingCredits: max(0, remaining),
            tokensRemaining: tokensRemaining.map { max(0, $0) },
            baselineCredits: baseline,
            dailyFreeCredits: dailyFree.flatMap { $0 > 0 ? $0 : nil },
            lastRefillAt: refillAt,
            subscriptionTier: tier
        )
    }
}

// MARK: - Self Tests

enum GoogleFlowQuotaSelfTest {
    static func run() throws {
        let sampleHTML = #"<script>window.WIZ_global_data = {"SNlM0e":"sample-csrf:1700000000","cfb2h":"boq_labs-ai-sandbox-frontend_20261203.00_p0","FdrFJe":"1234567890"};</script>"#
        let wiz = FlowQuotaReader.extractWizSession(from: sampleHTML)
        precondition(wiz?.token == "sample-csrf:1700000000" && wiz?.sessionID == "1234567890")

        let flowResp = ")]}'\n\n138\n[[\"wrb.fr\",\"nzlxg\",\"[1028,1,2,2,null,1028,[1798301599]]\",null,null,null,\"generic\"]]\n"
        let flow = try FlowQuotaReader.parseCreditsResponse(Data(flowResp.utf8))
        precondition(flow.remainingCredits == 1028 && flow.baselineCredits == 1000 && flow.remainingPercent == 100)
        precondition(flow.resetsAt == 1798301599)

        let sessionJSON = #"{"access_token":"tok_test_abc","refresh_token":"ref_1","expires_at":1796370000}"#
        let encoded = "base64-" + Data(sessionJSON.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let mid = encoded.index(encoded.startIndex, offsetBy: encoded.count / 2)
        let chunkedCookies = [
            "sb-sb-auth-token.0": String(encoded[..<mid]),
            "sb-sb-auth-token.1": String(encoded[mid...]),
            "_ga": "GA1.1.123"
        ]
        let parsedSession = FlowMusicQuotaReader.extractSupabaseSession(from: chunkedCookies)
        precondition(parsedSession?.accessToken == "tok_test_abc" && parsedSession?.expiresAt == 1796370000)

        let musicResp = #"{"data":{"tokens_remaining":126360.0,"credits_remaining":10530.0},"add_token_transactions":[{"type":"subscription-refill","credits":10000,"created_at":"2026-12-04T07:05:14.419669Z"},{"type":"daily-free","credits":30,"created_at":"2026-12-04T07:05:14.382762Z"}]}"#
        let music = try FlowMusicQuotaReader.parseCreditsResponse(Data(musicResp.utf8))
        precondition(music.remainingCredits == 10530 && music.baselineCredits == 10000 && music.remainingPercent == 100)
        precondition(music.subscriptionTier == "Plus" && music.dailyFreeCredits == 30 && music.lastRefillAt != nil)
    }
}
