import Foundation
import SQLite3

// MARK: - Minimal Protobuf Wire Decoder (Zero External Dependencies)

struct ProtoField {
    let number: Int
    let wireType: Int
    let varint: UInt64
    let bytes: Data
}

enum ProtoWireDecoder {
    static func decode(_ data: Data) -> [ProtoField] {
        var fields: [ProtoField] = []
        let raw = [UInt8](data)
        var i = 0
        let n = raw.count

        func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while i < n {
                let b = raw[i]
                i += 1
                result |= UInt64(b & 0x7F) << shift
                if (b & 0x80) == 0 { return result }
                shift += 7
                if shift >= 64 { return nil }
            }
            return nil
        }

        while i < n {
            guard let tag = readVarint(), tag > 0 else { break }
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)
            switch wireType {
            case 0: // varint
                guard let val = readVarint() else { return fields }
                fields.append(ProtoField(number: fieldNumber, wireType: 0, varint: val, bytes: Data()))
            case 1: // 64-bit fixed
                guard i + 8 <= n else { return fields }
                let slice = Data(raw[i..<(i + 8)])
                i += 8
                fields.append(ProtoField(number: fieldNumber, wireType: 1, varint: 0, bytes: slice))
            case 2: // length-delimited
                guard let lenU64 = readVarint(), lenU64 <= UInt64(n - i) else { return fields }
                let len = Int(lenU64)
                let slice = Data(raw[i..<(i + len)])
                i += len
                fields.append(ProtoField(number: fieldNumber, wireType: 2, varint: 0, bytes: slice))
            case 5: // 32-bit fixed
                guard i + 4 <= n else { return fields }
                let slice = Data(raw[i..<(i + 4)])
                i += 4
                fields.append(ProtoField(number: fieldNumber, wireType: 5, varint: 0, bytes: slice))
            default:
                // Unknown/deprecated wire type — stop parsing this message safely
                return fields
            }
        }
        return fields
    }

    static func decodePackedVarints(_ data: Data) -> [Int64] {
        var values: [Int64] = []
        let raw = [UInt8](data)
        var i = 0
        let n = raw.count
        while i < n {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            var done = false
            while i < n {
                let b = raw[i]
                i += 1
                result |= UInt64(b & 0x7F) << shift
                if (b & 0x80) == 0 { done = true; break }
                shift += 7
                if shift >= 64 { return values }
            }
            if done { values.append(Int64(bitPattern: result)) }
        }
        return values
    }

    /// Extracts a Unix timestamp (seconds + nanos) from a google.protobuf.Timestamp message.
    static func decodeTimestampSeconds(_ data: Data) -> Double? {
        var secs: Double?
        var nanos: Double = 0
        for field in decode(data) where field.wireType == 0 {
            if field.number == 1 {
                let value = Double(Int64(bitPattern: field.varint))
                if value >= 1_600_000_000 && value <= 2_200_000_000 { secs = value }
            } else if field.number == 2 {
                let value = Int64(bitPattern: field.varint)
                if value >= 0 && value < 1_000_000_000 { nanos = Double(value) / 1_000_000_000.0 }
            }
        }
        return secs.map { $0 + nanos }
    }

    /// Extracts duration in seconds from a google.protobuf.Duration message (missing seconds = 0).
    static func decodeDurationSeconds(_ data: Data) -> Double? {
        var secs: Double = 0
        var nanos: Double = 0
        var sawField = false
        for field in decode(data) where field.wireType == 0 {
            if field.number == 1 {
                let value = Int64(bitPattern: field.varint)
                if value >= 0 && value <= 86_400 { secs = Double(value); sawField = true }
            } else if field.number == 2 {
                let value = Int64(bitPattern: field.varint)
                if value >= 0 && value < 1_000_000_000 { nanos = Double(value) / 1_000_000_000.0; sawField = true }
            }
        }
        let total = secs + nanos
        return sawField && total > 0 ? total : nil
    }

    // MARK: Encoder Helpers (Used by Self-Tests)

    static func encodeVarint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return out
    }

    static func encodeVarintField(_ number: Int, _ value: UInt64) -> Data {
        encodeVarint(UInt64((number << 3) | 0)) + encodeVarint(value)
    }

    static func encodeBytesField(_ number: Int, _ payload: Data) -> Data {
        encodeVarint(UInt64((number << 3) | 2)) + encodeVarint(UInt64(payload.count)) + payload
    }

    static func encodeStringField(_ number: Int, _ text: String) -> Data {
        encodeBytesField(number, Data(text.utf8))
    }
}

// MARK: - Antigravity Model Pricing Catalog

enum AntigravityPricing {
    struct Rate {
        let input: Decimal
        let cached: Decimal
        let cacheWrite: Decimal
        let output: Decimal
        let longPromptThreshold: Int64?
        let longInput: Decimal?
        let longCached: Decimal?
        let longOutput: Decimal?

        init(input: Decimal, cached: Decimal, cacheWrite: Decimal? = nil, output: Decimal,
             longPromptThreshold: Int64? = nil, longInput: Decimal? = nil,
             longCached: Decimal? = nil, longOutput: Decimal? = nil) {
            self.input = input
            self.cached = cached
            self.cacheWrite = cacheWrite ?? input
            self.output = output
            self.longPromptThreshold = longPromptThreshold
            self.longInput = longInput
            self.longCached = longCached
            self.longOutput = longOutput
        }
    }

    /// Public API per-1M-token reference rates for Antigravity models (USD).
    static let rates: [String: Rate] = [
        "gemini-3.1-pro": Rate(input: 2, cached: Decimal(string: "0.20")!, output: 12,
                               longPromptThreshold: 200_000, longInput: 4,
                               longCached: Decimal(string: "0.40")!, longOutput: 18),
        "gemini-3.1-pro-low": Rate(input: 2, cached: Decimal(string: "0.20")!, output: 12,
                                   longPromptThreshold: 200_000, longInput: 4,
                                   longCached: Decimal(string: "0.40")!, longOutput: 18),
        "gemini-3-flash": Rate(input: Decimal(string: "0.50")!, cached: Decimal(string: "0.05")!, output: 3),
        "gemini-3.5-flash": Rate(input: Decimal(string: "0.50")!, cached: Decimal(string: "0.05")!, output: 3),
        "gemini-3.7-flash": Rate(input: Decimal(string: "0.75")!, cached: Decimal(string: "0.075")!, output: Decimal(string: "3.75")!),
        "gemini-3.8-flash": Rate(input: Decimal(string: "0.75")!, cached: Decimal(string: "0.075")!, output: Decimal(string: "3.75")!),
        "gemini-4-hydrogen": Rate(input: Decimal(string: "1.50")!, cached: Decimal(string: "0.075")!, output: Decimal(string: "7.50")!),
        "gemini-4-argon": Rate(input: 2, cached: Decimal(string: "0.10")!, output: 10),
        "gemini-4-carbon": Rate(input: 2, cached: Decimal(string: "0.10")!, output: 10),
        "gemini-4-neon": Rate(input: 3, cached: Decimal(string: "0.15")!, output: 15),
        "gemini-2.5-pro": Rate(input: Decimal(string: "1.25")!, cached: Decimal(string: "0.125")!, output: 10,
                               longPromptThreshold: 200_000, longInput: Decimal(string: "2.50")!,
                               longCached: Decimal(string: "0.25")!, longOutput: 15),
        "gemini-2.5-flash": Rate(input: Decimal(string: "0.30")!, cached: Decimal(string: "0.03")!, output: Decimal(string: "2.50")!),
        "claude-sonnet-5.5": Rate(input: 2, cached: Decimal(string: "0.10")!, cacheWrite: Decimal(string: "2.50")!, output: 10),
        "claude-sonnet-5": Rate(input: 2, cached: Decimal(string: "0.20")!, cacheWrite: Decimal(string: "2.50")!, output: 10),
        "claude-sonnet-4.6": Rate(input: 3, cached: Decimal(string: "0.30")!, cacheWrite: Decimal(string: "3.75")!, output: 15),
        "claude-sonnet-4.5": Rate(input: 3, cached: Decimal(string: "0.30")!, cacheWrite: Decimal(string: "3.75")!, output: 15),
        "claude-opus-5.5": Rate(input: 4, cached: Decimal(string: "0.20")!, cacheWrite: 5, output: 20),
        "claude-opus-5": Rate(input: 5, cached: Decimal(string: "0.50")!, cacheWrite: Decimal(string: "6.25")!, output: 25),
        "claude-opus-4.8": Rate(input: 5, cached: Decimal(string: "0.50")!, cacheWrite: Decimal(string: "6.25")!, output: 25),
        "claude-opus-4.6": Rate(input: 5, cached: Decimal(string: "0.50")!, cacheWrite: Decimal(string: "6.25")!, output: 25),
        "claude-opus-4.5": Rate(input: 5, cached: Decimal(string: "0.50")!, cacheWrite: Decimal(string: "6.25")!, output: 25),
        "claude-haiku-5.5": Rate(input: Decimal(string: "0.10")!, cached: Decimal(string: "0.01")!, cacheWrite: Decimal(string: "0.125")!, output: Decimal(string: "0.50")!,
                                 longPromptThreshold: 100_000, longInput: Decimal(string: "0.50")!,
                                 longCached: Decimal(string: "0.05")!, longOutput: Decimal(string: "2.50")!),
        "claude-fable-5.2": Rate(input: 8, cached: Decimal(string: "0.20")!, cacheWrite: 10, output: 40),
        "claude-mythos-5.2": Rate(input: 8, cached: Decimal(string: "0.20")!, cacheWrite: 10, output: 40),
        "claude-fable-5.1": Rate(input: 10, cached: Decimal(string: "0.25")!, cacheWrite: Decimal(string: "12.50")!, output: 50),
        "claude-mythos-5.1": Rate(input: 10, cached: Decimal(string: "0.25")!, cacheWrite: Decimal(string: "12.50")!, output: 50),
    ]

    /// Official price changes; a record uses the latest entry whose start date is not after it, otherwise `rates`.
    static let scheduledRates: [String: [(since: Date, rate: Rate)]] = {
        let dec2026 = ISO8601DateFormatter().date(from: "2026-12-01T00:00:00Z")!
        let jan2027 = ISO8601DateFormatter().date(from: "2027-01-01T00:00:00Z")!
        let gemini4 = Rate(input: 4, cached: Decimal(string: "0.20")!, output: 20)
        let flash = Rate(input: Decimal(string: "1.50")!, cached: Decimal(string: "0.15")!, output: Decimal(string: "7.50")!)
        return [
            "gemini-4-carbon": [(dec2026, gemini4)],
            "gemini-4-argon": [(dec2026, gemini4)],
            "gemini-3.8-flash": [(jan2027, flash)],
            "gemini-3.7-flash": [(jan2027, flash)],
        ]
    }()

    static func rate(for model: String, at date: Date) -> Rate? {
        scheduledRates[model]?.last(where: { date >= $0.since })?.rate ?? rates[model]
    }

    /// Maps Antigravity placeholders, config IDs, and display names to canonical model IDs.
    static func normalizeModel(displayName: String?, modelEnum: String?, configID: String?) -> String {
        let candidates = [displayName, modelEnum, configID].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let joined = candidates.joined(separator: " ").lowercased()

        // Placeholder catalog (Antigravity 2.19+ GetAvailableModels)
        if joined.contains("placeholder_m16") || joined.contains("placeholder_m37") { return "gemini-3.1-pro" }
        if joined.contains("placeholder_m36") { return "gemini-3.1-pro-low" }
        if joined.contains("placeholder_m84") { return "gemini-3.5-flash" }
        if joined.contains("placeholder_m18") { return "gemini-3-flash" }
        if joined.contains("placeholder_m35") { return "claude-sonnet-4.6" }
        if joined.contains("placeholder_m26") { return "claude-opus-4.6" }

        // Explicit model names
        if joined.contains("hydrogen") { return "gemini-4-hydrogen" }
        if joined.contains("carbon") { return "gemini-4-carbon" }
        if joined.contains("argon") { return "gemini-4-argon" }
        if joined.contains("neon") { return "gemini-4-neon" }
        if joined.contains("3.8") && joined.contains("flash") { return "gemini-3.8-flash" }
        if joined.contains("3.7") && joined.contains("flash") { return "gemini-3.7-flash" }
        if joined.contains("3.5") && joined.contains("flash") { return "gemini-3.5-flash" }
        if joined.contains("3.1") && joined.contains("pro") {
            return joined.contains("low") ? "gemini-3.1-pro-low" : "gemini-3.1-pro"
        }
        if joined.contains("3") && joined.contains("flash") { return "gemini-3-flash" }
        if joined.contains("2.5") && joined.contains("pro") { return "gemini-2.5-pro" }
        if joined.contains("2.5") && joined.contains("flash") { return "gemini-2.5-flash" }
        if joined.contains("fable") && joined.contains("5.2") { return "claude-fable-5.2" }
        if joined.contains("fable") && joined.contains("5.1") { return "claude-fable-5.1" }
        if joined.contains("fable") { return "claude-fable-5.2" }
        if joined.contains("mythos") && joined.contains("5.2") { return "claude-mythos-5.2" }
        if joined.contains("mythos") && joined.contains("5.1") { return "claude-mythos-5.1" }
        if joined.contains("mythos") { return "claude-mythos-5.2" }
        if joined.contains("opus") && (joined.contains("5.5") || joined.contains("5-5")) { return "claude-opus-5.5" }
        if joined.contains("opus") && (joined.contains("4.8") || joined.contains("4-8")) { return "claude-opus-4.8" }
        if joined.contains("opus") && (joined.contains("4.6") || joined.contains("4-6")) { return "claude-opus-4.6" }
        if joined.contains("opus") && (joined.contains("4.5") || joined.contains("4-5")) { return "claude-opus-4.5" }
        if joined.contains("opus") && joined.contains("5") { return "claude-opus-5" }
        if joined.contains("opus") { return "claude-opus-5.5" }
        if joined.contains("sonnet") && (joined.contains("5.5") || joined.contains("5-5")) { return "claude-sonnet-5.5" }
        if joined.contains("sonnet") && (joined.contains("4.6") || joined.contains("4-6")) { return "claude-sonnet-4.6" }
        if joined.contains("sonnet") && (joined.contains("4.5") || joined.contains("4-5")) { return "claude-sonnet-4.5" }
        if joined.contains("sonnet") && joined.contains("5") { return "claude-sonnet-5" }
        if joined.contains("sonnet") { return "claude-sonnet-5.5" }
        if joined.contains("haiku") { return "claude-haiku-5.5" }
        if joined.contains("gemini-pro") { return "gemini-3.1-pro" }
        if joined.contains("gemini-flash") { return "gemini-3-flash" }

        // GPT models pass through to CodexTokenPricing if present
        for candidate in candidates {
            let lower = candidate.lowercased()
            if lower.hasPrefix("gpt-") { return lower }
        }
        return candidates.first ?? "未知模型"
    }

    static func breakdown(model: String, amounts: CodexTokenAmounts, at date: Date) -> CodexTokenCosts {
        guard amounts.valid,
              let uncached = amounts.uncached,
              let cached = amounts.cached,
              let write = amounts.cacheWrite else {
            return CodexTokenCosts(serviceTiers: ["Antigravity"])
        }
        if let rate = rate(for: model, at: date) {
            let promptSize = uncached + cached
            let isLong = rate.longPromptThreshold.map { promptSize >= $0 } ?? false
            let inRate = isLong ? (rate.longInput ?? rate.input) : rate.input
            let cachedRate = isLong ? (rate.longCached ?? rate.cached) : rate.cached
            let outRate = isLong ? (rate.longOutput ?? rate.output) : rate.output
            let writeRate = rate.cacheWrite
            return CodexTokenCosts(
                uncached: Decimal(uncached) * inRate / 1_000_000,
                cached: Decimal(cached) * cachedRate / 1_000_000,
                cacheWrite: Decimal(write) * writeRate / 1_000_000,
                output: Decimal(amounts.output) * outRate / 1_000_000,
                reasoning: Decimal(amounts.reasoning ?? 0) * outRate / 1_000_000,
                serviceTiers: [isLong ? "长上下文 (>200k)" : "标准"]
            )
        }
        if model.hasPrefix("gpt-") {
            return CodexTokenPricing.breakdown(model: model, amounts: amounts, serviceTier: "default",
                                               rates: CodexTokenPricing.currentRates)
        }
        return CodexTokenCosts(serviceTiers: ["未收录费率"])
    }
}

// MARK: - Antigravity Local SQLite Token Usage Reader

final class AntigravityTokenUsageReader {
    static let cloudDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/AI Subscription Bar/AntigravityUsage/v1", isDirectory: true)
    static let cacheDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/AI Subscription Bar/AntigravityUsageCache/v1", isDirectory: true)

    struct TurnRecord {
        let dedupKey: String
        let occurredAt: Double
        let model: String
        let amounts: CodexTokenAmounts
        let responseSeconds: Double?
    }

    private struct StepTiming {
        let start: Double?
        let streamDuration: Double?
    }

    private struct CachedDB {
        let size: UInt64
        let modified: Date?
        let turns: [TurnRecord]
        let skipped: Int
    }

    private let conversationDirs: [URL]
    private var cache: [String: CachedDB] = [:]
    private let iso: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    init(conversationDirs: [URL]? = nil) {
        if let conversationDirs {
            self.conversationDirs = conversationDirs
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser
            self.conversationDirs = [
                home.appendingPathComponent(".gemini/antigravity/conversations"),
                home.appendingPathComponent(".gemini/antigravity-cli/conversations"),
                home.appendingPathComponent(".gemini/antigravity-ide/conversations")
            ]
        }
    }

    func read(now: Date = Date(), timeZone: TimeZone = .current,
              weeklyRange: DateInterval? = nil, range: DateInterval? = nil,
              sync: CodexUsageSync? = nil, device: String? = nil) throws -> CodexTokenUsageSnapshot {
        if let range, range.duration == 0 { throw CodexTokenUsageError.invalidRange }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var periods = [CodexTokenUsagePeriod(name: "今日", interval: calendar.dateInterval(of: .day, for: now)!)]
        if let weeklyRange, weeklyRange.start <= now, now < weeklyRange.end {
            periods.append(CodexTokenUsagePeriod(name: "当前周额度", interval: weeklyRange))
        }
        if let range {
            let lastDay = range.end.addingTimeInterval(-1)
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.timeZone = timeZone
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = calendar.isDate(range.start, equalTo: now, toGranularity: .year)
                && calendar.isDate(lastDay, equalTo: now, toGranularity: .year) ? "M/d" : "yy/M/d"
            periods.append(CodexTokenUsagePeriod(
                name: formatter.string(from: range.start) + "–" + formatter.string(from: lastDay),
                interval: range, isDateQuery: true
            ))
        }

        let fm = FileManager.default
        var livePaths = Set<String>()
        var unreadable = 0
        var foundAnyDB = false

        for dir in conversationDirs {
            guard fm.fileExists(atPath: dir.path) else { continue }
            guard let entries = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else {
                unreadable += 1
                continue
            }
            for url in entries where url.pathExtension == "db" {
                foundAnyDB = true
                livePaths.insert(url.path)
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let size = UInt64(values?.fileSize ?? 0)
                let modified = values?.contentModificationDate
                // Also include WAL mtime/size so active sessions invalidate cache
                let walURL = URL(fileURLWithPath: url.path + "-wal")
                let walValues = try? walURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let combinedSize = size &+ UInt64(walValues?.fileSize ?? 0)
                let latestMod = [modified, walValues?.contentModificationDate].compactMap { $0 }.max()

                if let existing = cache[url.path], existing.size == combinedSize, existing.modified == latestMod {
                    continue
                }
                do {
                    let parsed = try parseConversationDB(url, fallbackTimestamp: (latestMod ?? now).timeIntervalSince1970)
                    cache[url.path] = CachedDB(size: combinedSize, modified: latestMod, turns: parsed.turns, skipped: parsed.skipped)
                } catch {
                    unreadable += 1
                }
            }
        }
        cache = cache.filter { livePaths.contains($0.key) }

        guard foundAnyDB || sync != nil else {
            throw GoogleQuotaError.parse("未找到本地 Antigravity 会话记录")
        }

        // Deduplicate local turns across directories by generation UUID / response ID
        var seenKeys = Set<String>()
        var localRecords: [CodexUsageRecord] = []
        var totalSkipped = 0
        for db in cache.values {
            totalSkipped += db.skipped
            for turn in db.turns {
                guard seenKeys.insert(turn.dedupKey).inserted else { continue }
                let roundedTime = (turn.occurredAt * 1000.0).rounded() / 1000.0
                let ts = iso.string(from: Date(timeIntervalSince1970: roundedTime))
                let reqKey = CodexUsageRecord.digest(Data(("agy:" + turn.dedupKey).utf8))
                let record = CodexUsageRecord(
                    timestamp: ts,
                    occurredAt: roundedTime,
                    model: turn.model,
                    serviceTier: "default",
                    cumulative: nil,
                    amounts: turn.amounts,
                    responseSeconds: turn.responseSeconds,
                    requestKey: reqKey,
                    source: "antigravity"
                )
                if record.valid { localRecords.append(record) }
            }
        }

        var syncWarnings = Set<String>()
        let shared = sync?.exchange(local: localRecords, selectedDevice: device, now: now)
        let records = shared?.records ?? CodexUsageRecord.merged(localRecords, warnings: &syncWarnings)

        let querySince = periods.map { $0.interval.start }.min()!
        let dayFormatter = DateFormatter()
        dayFormatter.calendar = calendar
        dayFormatter.timeZone = timeZone
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.dateFormat = "yyyy-MM-dd"
        var unpricedModels = Set<String>()
        for record in records where record.occurredAt >= querySince.timeIntervalSince1970 && record.occurredAt <= now.timeIntervalSince1970 {
            let date = Date(timeIntervalSince1970: record.occurredAt)
            let dayKey = dayFormatter.string(from: date)
            let group = CodexTokenUsageGroup(model: record.model, tier: .standard)
            let costs = AntigravityPricing.breakdown(model: record.model, amounts: record.amounts, at: date)
            if costs.serviceTiers.contains("未收录费率") {
                unpricedModels.insert(record.model)
            }
            for index in periods.indices where date >= periods[index].interval.start && date < periods[index].interval.end {
                periods[index].models[group] = try (periods[index].models[group] ?? CodexTokenAmounts()).adding(record.amounts)
                periods[index].costs[group] = (periods[index].costs[group] ?? CodexTokenCosts()).adding(costs)
                periods[index].performance[group, default: CodexOutputPerformance()].include(record)
                var day = periods[index].daily[dayKey] ?? CodexDailyUsage()
                day.usd += costs.total
                day.input += record.amounts.input
                day.cached += record.amounts.cached ?? 0
                day.cacheWrite += record.amounts.cacheWrite ?? 0
                day.output += record.amounts.output
                day.reasoning += record.amounts.reasoning ?? 0
                day.requests += 1
                periods[index].daily[dayKey] = day
            }
        }

        if !unpricedModels.isEmpty {
            syncWarnings.insert("费率待补充：" + unpricedModels.sorted().joined(separator: "、"))
        }
        for period in periods { _ = try period.total }
        var snapshot = CodexTokenUsageSnapshot(
            periods: periods,
            updated: now,
            timeZone: timeZone.identifier,
            unreadableFiles: unreadable,
            skippedEvents: totalSkipped,
            usageWarnings: syncWarnings.sorted()
        )
        snapshot.devices = shared?.devices ?? []
        snapshot.syncMessage = shared?.message
        return snapshot
    }

    private func parseConversationDB(_ dbURL: URL, fallbackTimestamp: Double) throws -> (turns: [TurnRecord], skipped: Int) {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ai-subscription-bar-agy-db-\(UUID().uuidString)")
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: tempDir) }

        let copiedDB = tempDir.appendingPathComponent("conv.db")
        try fm.copyItem(at: dbURL, to: copiedDB)
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: dbURL.path + suffix)
            if fm.fileExists(atPath: sidecar.path) {
                try? fm.copyItem(at: sidecar, to: URL(fileURLWithPath: copiedDB.path + suffix))
            }
        }

        var db: OpaquePointer?
        let openStatus = sqlite3_open_v2(copiedDB.path, &db, SQLITE_OPEN_READONLY, nil)
        if openStatus != SQLITE_OK {
            if let db { sqlite3_close(db) }
            db = nil
            guard sqlite3_open_v2(copiedDB.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, db != nil else {
                if let db { sqlite3_close(db) }
                throw GoogleQuotaError.parse("无法读取 \(dbURL.lastPathComponent)")
            }
        }
        guard let db else {
            throw GoogleQuotaError.parse("无法读取 \(dbURL.lastPathComponent)")
        }
        defer { sqlite3_close(db) }

        // 1. Read optional step timestamps & stream spans (`steps.metadata` Field 1 = start, Field 6 = first chunk, Field 7 = last chunk)
        var stepTimings: [Int64: StepTiming] = [:]
        var stepsStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT idx, metadata FROM steps", -1, &stepsStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(stepsStmt) }
            while sqlite3_step(stepsStmt) == SQLITE_ROW {
                let idx = sqlite3_column_int64(stepsStmt, 0)
                if let blob = sqlite3_column_blob(stepsStmt, 1) {
                    let count = Int(sqlite3_column_bytes(stepsStmt, 1))
                    if count > 0 {
                        let data = Data(bytes: blob, count: count)
                        let timing = extractStepTiming(from: data)
                        if timing.start != nil || timing.streamDuration != nil {
                            stepTimings[idx] = timing
                        }
                    }
                }
            }
        }

        // 2. Read `gen_metadata (idx, data)`
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT idx, data FROM gen_metadata", -1, &stmt, nil) == SQLITE_OK else {
            // Empty or non-conversation DB without gen_metadata
            return ([], 0)
        }
        defer { sqlite3_finalize(stmt) }

        var turns: [TurnRecord] = []
        var skipped = 0
        let fileTag = dbURL.deletingPathExtension().lastPathComponent

        while sqlite3_step(stmt) == SQLITE_ROW {
            let idx = sqlite3_column_int64(stmt, 0)
            guard let blob = sqlite3_column_blob(stmt, 1) else { continue }
            let count = Int(sqlite3_column_bytes(stmt, 1))
            guard count > 0 else { continue }
            let data = Data(bytes: blob, count: count)
            if let turn = decodeGenMetadata(data, fileTag: fileTag, rowIndex: idx,
                                            stepTimings: stepTimings, fallbackTimestamp: fallbackTimestamp) {
                turns.append(turn)
            } else {
                skipped += 1
            }
        }
        return (turns, skipped)
    }

    private func extractStepTiming(from metadata: Data) -> StepTiming {
        var start: Double?
        var firstChunk: Double?
        var endChunk: Double?
        for field in ProtoWireDecoder.decode(metadata) where field.wireType == 2 {
            if field.number == 1 { start = ProtoWireDecoder.decodeTimestampSeconds(field.bytes) }
            else if field.number == 6 { firstChunk = ProtoWireDecoder.decodeTimestampSeconds(field.bytes) }
            else if field.number == 7 { endChunk = ProtoWireDecoder.decodeTimestampSeconds(field.bytes) }
        }
        // End-to-end duration (start -> last chunk, including TTFT) to match CodexResponseTimingReader.
        let totalDuration: Double?
        if let start, let endChunk, endChunk > start {
            totalDuration = endChunk - start
        } else if let firstChunk, let endChunk, endChunk > firstChunk {
            totalDuration = endChunk - firstChunk
        } else {
            totalDuration = nil
        }
        return StepTiming(start: start, streamDuration: totalDuration)
    }

    private func decodeGenMetadata(_ data: Data, fileTag: String, rowIndex: Int64,
                                   stepTimings: [Int64: StepTiming], fallbackTimestamp: Double) -> TurnRecord? {
        var chatModelBytes: Data?
        var stepIndices: [Int64] = []

        for field in ProtoWireDecoder.decode(data) {
            switch (field.number, field.wireType) {
            case (1, 2):
                chatModelBytes = field.bytes
            case (2, 2):
                stepIndices.append(contentsOf: ProtoWireDecoder.decodePackedVarints(field.bytes))
            case (2, 0):
                stepIndices.append(Int64(bitPattern: field.varint))
            default:
                break
            }
        }

        guard let chatModelBytes else { return nil }
        var usageBytes: Data?
        var chatTimestamp: Double?
        var nativeTTFTSeconds: Double?
        var nativeStreamSeconds: Double?
        var configID: String?
        var modelEnum: String?
        var displayName: String?

        for field in ProtoWireDecoder.decode(chatModelBytes) {
            switch (field.number, field.wireType) {
            case (4, 2):
                usageBytes = field.bytes
            case (9, 2):
                // Field 9 (ChatStartMetadata) -> Field 4 (created_at Timestamp)
                for sub in ProtoWireDecoder.decode(field.bytes) where sub.number == 4 && sub.wireType == 2 {
                    if let ts = ProtoWireDecoder.decodeTimestampSeconds(sub.bytes) {
                        chatTimestamp = ts
                    }
                }
            case (11, 2):
                // Field 11 (google.protobuf.Duration): TTFT (wait before first token)
                nativeTTFTSeconds = ProtoWireDecoder.decodeDurationSeconds(field.bytes)
            case (12, 2):
                // Field 12 (google.protobuf.Duration): streaming generation duration
                nativeStreamSeconds = ProtoWireDecoder.decodeDurationSeconds(field.bytes)
            case (19, 2):
                if let str = String(data: field.bytes, encoding: .utf8), !str.isEmpty {
                    configID = str
                }
            case (20, 2):
                // Map entry: Field 1 = key, Field 2 = value
                var k: String?
                var v: String?
                for kv in ProtoWireDecoder.decode(field.bytes) where kv.wireType == 2 {
                    if kv.number == 1 { k = String(data: kv.bytes, encoding: .utf8) }
                    else if kv.number == 2 { v = String(data: kv.bytes, encoding: .utf8) }
                }
                if k == "model_enum", let v, !v.isEmpty { modelEnum = v }
                else if k == "display_name", let v, !v.isEmpty, displayName == nil { displayName = v }
            case (21, 2):
                if let str = String(data: field.bytes, encoding: .utf8), !str.isEmpty {
                    displayName = str
                }
            default:
                break
            }
        }

        guard let usageBytes else { return nil }
        var uncachedInput: Int64 = 0
        var totalOutputField: Int64 = 0
        var cacheWrite: Int64 = 0
        var cacheRead: Int64 = 0
        var thinkingOutput: Int64 = 0
        var responseOutput: Int64 = 0
        var responseID: String?

        for field in ProtoWireDecoder.decode(usageBytes) {
            switch (field.number, field.wireType) {
            case (2, 0): uncachedInput = Int64(bitPattern: field.varint)
            case (3, 0): totalOutputField = Int64(bitPattern: field.varint)
            case (4, 0): cacheWrite = Int64(bitPattern: field.varint)
            case (5, 0): cacheRead = Int64(bitPattern: field.varint)
            case (9, 0): thinkingOutput = Int64(bitPattern: field.varint)
            case (10, 0): responseOutput = Int64(bitPattern: field.varint)
            case (11, 2):
                if let str = String(data: field.bytes, encoding: .utf8), !str.isEmpty {
                    responseID = str
                }
            default:
                break
            }
        }

        guard uncachedInput >= 0, cacheWrite >= 0, cacheRead >= 0,
              totalOutputField >= 0, thinkingOutput >= 0, responseOutput >= 0 else {
            return nil
        }

        let totalInput = uncachedInput + cacheRead + cacheWrite
        let totalOutput: Int64
        if responseOutput > 0 || thinkingOutput > 0 {
            totalOutput = max(totalOutputField, responseOutput + thinkingOutput)
        } else {
            totalOutput = totalOutputField
        }
        guard totalInput + totalOutput > 0 else { return nil }

        let amounts = CodexTokenAmounts(
            input: totalInput,
            cached: cacheRead,
            cacheWrite: cacheWrite,
            output: totalOutput,
            reasoning: thinkingOutput
        )
        guard amounts.valid else { return nil }

        let occurredAt = chatTimestamp
            ?? stepIndices.compactMap { stepTimings[$0]?.start }.min()
            ?? fallbackTimestamp
        // End-to-end response duration = TTFT (Field 11) + streaming duration (Field 12), matching Codex.
        let nativeTotalSeconds: Double?
        if nativeTTFTSeconds != nil || nativeStreamSeconds != nil {
            let sum = (nativeTTFTSeconds ?? 0) + (nativeStreamSeconds ?? 0)
            nativeTotalSeconds = sum > 0 ? sum : nil
        } else {
            nativeTotalSeconds = nil
        }
        let candidateDuration = nativeTotalSeconds
            ?? stepIndices.compactMap { stepTimings[$0]?.streamDuration }.first
        let validResponseSeconds: Double?
        if let dur = candidateDuration, dur >= 0.05, totalOutput > 0, (Double(totalOutput) / dur) <= 10_000 {
            validResponseSeconds = dur
        } else {
            validResponseSeconds = nil
        }
        let model = AntigravityPricing.normalizeModel(displayName: displayName, modelEnum: modelEnum, configID: configID)
        // Field 4 (`genUUID`) is shared across all tool-loop calls in the same user turn;
        // deduplicate by per-request `responseID` (falling back to file + row index).
        let dedupKey = responseID.map { "\(fileTag):\($0)" } ?? "\(fileTag):row:\(rowIndex)"
        return TurnRecord(dedupKey: dedupKey, occurredAt: occurredAt, model: model, amounts: amounts, responseSeconds: validResponseSeconds)
    }

    // MARK: Self-Test

    static func selfTest() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ai-subscription-bar-agy-usage-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("conv-1.db")
        var db: OpaquePointer?
        precondition(sqlite3_open(dbURL.path, &db) == SQLITE_OK && db != nil)
        defer { sqlite3_close(db) }

        let createSQL = """
        CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB);
        CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
        """
        precondition(sqlite3_exec(db, createSQL, nil, nil, nil) == SQLITE_OK)

        let now = ISO8601DateFormatter().date(from: "2026-11-30T04:00:00Z")!
        let tsSecs = UInt64(Int64(now.timeIntervalSince1970) - 600)

        // Step 0 metadata with Field 1 = Timestamp(seconds = tsSecs)
        let tsProto = ProtoWireDecoder.encodeVarintField(1, tsSecs)
        let stepMeta = ProtoWireDecoder.encodeBytesField(1, tsProto)
        var stepStmt: OpaquePointer?
        precondition(sqlite3_prepare_v2(db, "INSERT INTO steps (idx, metadata) VALUES (?, ?)", -1, &stepStmt, nil) == SQLITE_OK)
        sqlite3_bind_int64(stepStmt, 1, 0)
        _ = stepMeta.withUnsafeBytes { ptr in
            sqlite3_bind_blob(stepStmt, 2, ptr.baseAddress, Int32(stepMeta.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        precondition(sqlite3_step(stepStmt) == SQLITE_DONE)
        sqlite3_finalize(stepStmt)

        // Row 1: Gemini 3.1 Pro via placeholder M16 (fallback to step 0 timestamp)
        // 100k uncached ($0.20) + 50k cached ($0.01) + 10k output ($0.12) = $0.33
        let usage1 = ProtoWireDecoder.encodeVarintField(2, 100_000)
            + ProtoWireDecoder.encodeVarintField(5, 50_000)
            + ProtoWireDecoder.encodeVarintField(9, 4_000)
            + ProtoWireDecoder.encodeVarintField(10, 6_000)
            + ProtoWireDecoder.encodeStringField(11, "resp-1")
        let kv1 = ProtoWireDecoder.encodeStringField(1, "model_enum")
            + ProtoWireDecoder.encodeStringField(2, "MODEL_PLACEHOLDER_M16")
        // End-to-end duration = 20s TTFT + 80s stream = 100s -> 10,000 output tokens / 100s = 100.0 tok/s
        let ttft20s = ProtoWireDecoder.encodeVarintField(1, 20)
        let stream80s = ProtoWireDecoder.encodeVarintField(1, 80)
        let chat1 = ProtoWireDecoder.encodeBytesField(4, usage1)
            + ProtoWireDecoder.encodeBytesField(11, ttft20s)
            + ProtoWireDecoder.encodeBytesField(12, stream80s)
            + ProtoWireDecoder.encodeStringField(19, "gemini-pro-default")
            + ProtoWireDecoder.encodeBytesField(20, kv1)
        let gen1 = ProtoWireDecoder.encodeBytesField(1, chat1)
            + ProtoWireDecoder.encodeBytesField(2, ProtoWireDecoder.encodeVarint(0))
            + ProtoWireDecoder.encodeStringField(4, "shared-invocation-uuid")

        // Row 2: Claude Sonnet 4.6 via placeholder M35 with explicit ChatStartMetadata timestamp & 50s TTFT + 150s stream = 200s (50.0 tok/s)
        // 100k uncached ($0.30) + 100k cached ($0.03) + 20k cacheWrite ($0.075) + 10k output ($0.15) = $0.555
        let usage2 = ProtoWireDecoder.encodeVarintField(2, 100_000)
            + ProtoWireDecoder.encodeVarintField(4, 20_000)
            + ProtoWireDecoder.encodeVarintField(5, 100_000)
            + ProtoWireDecoder.encodeVarintField(3, 10_000)
            + ProtoWireDecoder.encodeStringField(11, "resp-2")
        let startMeta2 = ProtoWireDecoder.encodeBytesField(4, tsProto)
        let ttft50s = ProtoWireDecoder.encodeVarintField(1, 50)
        let stream150s = ProtoWireDecoder.encodeVarintField(1, 150)
        let kv2 = ProtoWireDecoder.encodeStringField(1, "model_enum")
            + ProtoWireDecoder.encodeStringField(2, "MODEL_PLACEHOLDER_M35")
        let chat2 = ProtoWireDecoder.encodeBytesField(4, usage2)
            + ProtoWireDecoder.encodeBytesField(9, startMeta2)
            + ProtoWireDecoder.encodeBytesField(11, ttft50s)
            + ProtoWireDecoder.encodeBytesField(12, stream150s)
            + ProtoWireDecoder.encodeBytesField(20, kv2)
        let gen2 = ProtoWireDecoder.encodeBytesField(1, chat2)
            + ProtoWireDecoder.encodeStringField(4, "shared-invocation-uuid")

        for (idx, payload) in [(Int64(0), gen1), (Int64(1), gen2)] {
            var ins: OpaquePointer?
            precondition(sqlite3_prepare_v2(db, "INSERT INTO gen_metadata (idx, data) VALUES (?, ?)", -1, &ins, nil) == SQLITE_OK)
            sqlite3_bind_int64(ins, 1, idx)
            _ = payload.withUnsafeBytes { ptr in
                sqlite3_bind_blob(ins, 2, ptr.baseAddress, Int32(payload.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            precondition(sqlite3_step(ins) == SQLITE_DONE)
            sqlite3_finalize(ins)
        }

        let reader = AntigravityTokenUsageReader(conversationDirs: [tempDir])
        let zone = TimeZone(identifier: "Asia/Shanghai")!
        let snapshot = try reader.read(now: now, timeZone: zone)
        precondition(snapshot.periods.count == 1)
        let today = snapshot.periods[0]
        let total = try today.total
        precondition(total.input == 370_000 && total.cached == 150_000 && total.cacheWrite == 20_000 && total.output == 20_000 && total.reasoning == 4_000)
        precondition(today.estimatedUSD == Decimal(string: "0.885")!, "Expected $0.33 + $0.555 = $0.885, got \(today.estimatedUSD)")
        precondition(CodexTokenPricing.dollars(today.estimatedUSD) == "$0.89")
        let carbonAmounts = CodexTokenAmounts(input: 1_000_000, cached: 0, cacheWrite: 0, output: 1_000_000, reasoning: 0)
        let iso = ISO8601DateFormatter()
        precondition(AntigravityPricing.breakdown(model: "gemini-4-carbon", amounts: carbonAmounts,
                                                  at: iso.date(from: "2026-11-30T23:59:59Z")!).total == 12)
        precondition(AntigravityPricing.breakdown(model: "gemini-4-carbon", amounts: carbonAmounts,
                                                  at: iso.date(from: "2026-12-01T00:00:00Z")!).total == 24)
        let geminiPerf = today.performance[CodexTokenUsageGroup(model: "gemini-3.1-pro", tier: .standard)]
        precondition(geminiPerf?.average == 100.0 && geminiPerf?.samples == 1)
        let claudePerf = today.performance[CodexTokenUsageGroup(model: "claude-sonnet-4.6", tier: .standard)]
        precondition(claudePerf?.average == 50.0 && claudePerf?.samples == 1)

        if let bundled = AntigravitySessionInspectorPlugin.bundledSourceURL() {
            let pluginTemp = FileManager.default.temporaryDirectory
                .appendingPathComponent("agy-plugin-test-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("session-inspector", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: pluginTemp.deletingLastPathComponent()) }
            precondition(!AntigravitySessionInspectorPlugin.isInstalled(at: pluginTemp))
            try AntigravitySessionInspectorPlugin.install(from: bundled, to: pluginTemp)
            precondition(AntigravitySessionInspectorPlugin.isInstalled(at: pluginTemp))
            precondition(FileManager.default.isExecutableFile(atPath: pluginTemp.appendingPathComponent("bin/start.sh").path))
            try AntigravitySessionInspectorPlugin.uninstall(at: pluginTemp)
            precondition(!AntigravitySessionInspectorPlugin.isInstalled(at: pluginTemp))
        }
    }
}

enum AntigravitySessionInspectorPlugin {
    static let pluginDirName = "session-inspector"
    static let requiredRelativePaths = [
        "plugin.json",
        "mcp_config.json",
        "bin/start.sh",
        "dist/server.cjs",
        "dist/app.html",
        "skills/ctx/SKILL.md",
    ]

    static var defaultInstallURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/config/plugins", isDirectory: true)
            .appendingPathComponent(pluginDirName, isDirectory: true)
    }

    static func bundledSourceURL(fileManager: FileManager = .default) -> URL? {
        if let resURL = Bundle.main.resourceURL {
            let candidate = resURL.appendingPathComponent("antigravity-plugins/\(pluginDirName)", isDirectory: true)
            if fileManager.fileExists(atPath: candidate.appendingPathComponent("plugin.json").path) {
                return candidate
            }
        }
        let cwdCandidate = URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("Resources/antigravity-plugins/\(pluginDirName)", isDirectory: true)
        if fileManager.fileExists(atPath: cwdCandidate.appendingPathComponent("plugin.json").path) {
            return cwdCandidate
        }
        return nil
    }

    static func isInstalled(at installURL: URL = defaultInstallURL, fileManager: FileManager = .default) -> Bool {
        requiredRelativePaths.allSatisfy { rel in
            fileManager.fileExists(atPath: installURL.appendingPathComponent(rel).path)
        }
    }

    static func install(
        from sourceURL: URL? = nil,
        to installURL: URL = defaultInstallURL,
        fileManager: FileManager = .default
    ) throws {
        guard let src = sourceURL ?? bundledSourceURL(fileManager: fileManager) else {
            throw NSError(
                domain: "AntigravitySessionInspectorPlugin",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "未找到内置的 Session Inspector 插件资源，请重新构建应用。"]
            )
        }
        let parent = installURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: installURL.path) || (try? fileManager.destinationOfSymbolicLink(atPath: installURL.path)) != nil {
            try fileManager.removeItem(at: installURL)
        }
        try fileManager.copyItem(at: src, to: installURL)
        let startScript = installURL.appendingPathComponent("bin/start.sh")
        if fileManager.fileExists(atPath: startScript.path) {
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: startScript.path)
        }
    }

    static func uninstall(at installURL: URL = defaultInstallURL, fileManager: FileManager = .default) throws {
        if fileManager.fileExists(atPath: installURL.path) || (try? fileManager.destinationOfSymbolicLink(atPath: installURL.path)) != nil {
            try fileManager.removeItem(at: installURL)
        }
    }
}

