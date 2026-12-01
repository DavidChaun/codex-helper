import AppKit
import Foundation

enum UsageDashboard {
    static let directory: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("local.aisubscriptionbar/dashboard", isDirectory: true)
    }()

    static var htmlURL: URL { directory.appendingPathComponent("index.html") }
    static var dataJSURL: URL { directory.appendingPathComponent("data.js") }

    private static let writeQueue = DispatchQueue(label: "local.aisubscriptionbar.dashboard-writer", qos: .utility)

    static var isActive: Bool {
        FileManager.default.fileExists(atPath: dataJSURL.path)
    }

    struct ProviderInput {
        let id: String
        let name: String
        let quota: Quota?
        let quotaUpdated: Date?
        let snapshot: CodexTokenUsageSnapshot?
        let selectedDeviceID: String?
        let cloudEnabled: Bool
        let error: String?
    }

    static func open(activeProviderID: String, codex: ProviderInput, antigravity: ProviderInput) {
        let payload = buildPayload(activeProviderID: activeProviderID, codex: codex, antigravity: antigravity)
        writeQueue.async {
            do {
                let url = try writeFiles(payload: payload, writeHTML: true)
                DispatchQueue.main.async {
                    NSWorkspace.shared.open(url)
                }
            } catch {
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "无法打开额度面板"
                    alert.informativeText = error.localizedDescription
                    alert.runModal()
                }
            }
        }
    }

    static func syncIfActive(activeProviderID: String, codex: ProviderInput, antigravity: ProviderInput) {
        guard isActive else { return }
        let payload = buildPayload(activeProviderID: activeProviderID, codex: codex, antigravity: antigravity)
        writeQueue.async {
            _ = try? writeFiles(payload: payload, writeHTML: false)
        }
    }

    @discardableResult
    static func writeFiles(payload: [String: Any], writeHTML: Bool) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let jsonString = String(decoding: jsonData, as: UTF8.self)
            .replacingOccurrences(of: "</script>", with: "<\\/script>")
        let jsContent = "window.__CODEX_HELPER_DATA__ = \(jsonString);\nif (typeof window.__onCodexHelperData === 'function') { window.__onCodexHelperData(window.__CODEX_HELPER_DATA__); }\n"
        try Data(jsContent.utf8).write(to: dataJSURL, options: .atomic)
        if writeHTML || !fm.fileExists(atPath: htmlURL.path) {
            let html = dashboardHTML(initialJSON: jsonString)
            try Data(html.utf8).write(to: htmlURL, options: .atomic)
        }
        return htmlURL
    }

    static func buildPayload(activeProviderID: String, codex: ProviderInput, antigravity: ProviderInput) -> [String: Any] {
        let now = Date()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return [
            "generatedAt": iso.string(from: now),
            "generatedTimestamp": now.timeIntervalSince1970,
            "activeProvider": activeProviderID,
            "providers": [
                serializeProvider(codex),
                serializeProvider(antigravity)
            ]
        ]
    }

    private static func decimalDouble(_ value: Decimal) -> Double {
        NSDecimalNumber(decimal: value).doubleValue
    }

    private static func serializeProvider(_ input: ProviderInput) -> [String: Any] {
        let iso = ISO8601DateFormatter()
        let dateFmt = DateFormatter()
        dateFmt.dateFormat = "yyyy/MM/dd HH:mm"

        var bucketsPayload: [[String: Any]] = []
        if let quota = input.quota {
            for (_, bucket) in quota.buckets {
                let windowsPayload: [[String: Any]] = bucket.windows.map { w in
                    var dict: [String: Any] = [
                        "label": "\(w.label)额度",
                        "shortLabel": w.shortLabel,
                        "remaining": w.remaining,
                        "usedPercent": w.usedPercent
                    ]
                    if let reset = w.resetsAt {
                        dict["resetsAt"] = reset
                        dict["resetText"] = dateFmt.string(from: Date(timeIntervalSince1970: reset))
                    }
                    return dict
                }
                var b: [String: Any] = [
                    "name": bucket.limitName ?? input.name,
                    "windows": windowsPayload
                ]
                if let plan = bucket.planType { b["plan"] = plan }
                bucketsPayload.append(b)
            }
        }

        var periodsPayload: [[String: Any]] = []
        var timeZone = TimeZone.current.identifier
        var updatedText = ""
        var deviceScope = input.cloudEnabled ? "全部设备（去重合并）" : "本机"
        var syncMessage = ""

        if let snapshot = input.snapshot {
            timeZone = snapshot.timeZone
            let timeFmt = DateFormatter()
            timeFmt.dateFormat = "HH:mm:ss"
            updatedText = timeFmt.string(from: snapshot.updated)
            if input.cloudEnabled, let devID = input.selectedDeviceID,
               let dev = snapshot.devices.first(where: { $0.id == devID }) {
                deviceScope = dev.name
            }
            syncMessage = snapshot.syncMessage ?? ""

            for period in snapshot.periods {
                let totalAmounts = (try? period.total) ?? CodexTokenAmounts()
                let totalUSD = decimalDouble(period.estimatedUSD)
                var totalUncachedUSD: Decimal = 0
                var totalCachedUSD: Decimal = 0
                var totalCacheWriteUSD: Decimal = 0
                var totalOutputUSD: Decimal = 0
                var totalReasoningUSD: Decimal = 0
                var weightedOutput: Double = 0
                var weightedSeconds: Double = 0
                var totalSamples = 0
                var totalRequests = 0

                var modelsPayload: [[String: Any]] = []
                let sortedGroups = period.models.sorted {
                    let left = period.costs[$0.key]?.total ?? 0
                    let right = period.costs[$1.key]?.total ?? 0
                    if left != right { return left > right }
                    if $0.value.total != $1.value.total { return $0.value.total > $1.value.total }
                    return $0.key.title < $1.key.title
                }

                for (group, amounts) in sortedGroups {
                    let costs = period.costs[group] ?? CodexTokenCosts()
                    let perf = period.performance[group] ?? CodexOutputPerformance()
                    totalUncachedUSD += costs.uncached
                    totalCachedUSD += costs.cached
                    totalCacheWriteUSD += costs.cacheWrite
                    totalOutputUSD += costs.output
                    totalReasoningUSD += costs.reasoning
                    weightedOutput += perf.output
                    weightedSeconds += perf.seconds
                    totalSamples += perf.samples
                    totalRequests += perf.requests

                    let label = input.id == "codex" ? group.title : group.model
                    var m: [String: Any] = [
                        "name": label,
                        "model": group.model,
                        "tier": costs.serviceTiers.isEmpty ? group.tier.rawValue : costs.serviceTiers.sorted().joined(separator: " / "),
                        "usd": decimalDouble(costs.total),
                        "usdText": CodexTokenPricing.dollars(costs.total),
                        "uncachedUSD": decimalDouble(costs.uncached),
                        "cachedUSD": decimalDouble(costs.cached),
                        "cacheWriteUSD": decimalDouble(costs.cacheWrite),
                        "outputUSD": decimalDouble(costs.output),
                        "reasoningUSD": decimalDouble(costs.reasoning),
                        "totalTokens": amounts.total,
                        "input": amounts.input,
                        "uncached": amounts.uncached ?? max(0, amounts.input - (amounts.cached ?? 0) - (amounts.cacheWrite ?? 0)),
                        "cached": amounts.cached ?? 0,
                        "cacheWrite": amounts.cacheWrite ?? 0,
                        "output": amounts.output,
                        "reasoning": amounts.reasoning ?? 0,
                        "samples": perf.samples,
                        "requests": perf.requests
                    ]
                    if let avg = perf.average { m["tokPerSec"] = avg }
                    modelsPayload.append(m)
                }

                let dailyPayload: [[String: Any]] = period.daily.keys.sorted().compactMap { dayKey in
                    guard let d = period.daily[dayKey] else { return nil }
                    return [
                        "date": dayKey,
                        "usd": decimalDouble(d.usd),
                        "usdText": CodexTokenPricing.dollars(d.usd),
                        "totalTokens": d.totalTokens,
                        "input": d.input,
                        "cached": d.cached,
                        "cacheWrite": d.cacheWrite,
                        "output": d.output,
                        "reasoning": d.reasoning,
                        "requests": d.requests
                    ]
                }

                let startText = dateFmt.string(from: period.interval.start)
                let endDate = period.isDateQuery ? period.interval.end.addingTimeInterval(-1) : period.interval.end
                let endText = dateFmt.string(from: endDate)
                let avgTokPerSec: Any = (totalSamples > 0 && weightedSeconds > 0) ? (weightedOutput / weightedSeconds) : NSNull()
                let cacheHitRate: Double = totalAmounts.input > 0 ? Double(totalAmounts.cached ?? 0) / Double(totalAmounts.input) : 0

                periodsPayload.append([
                    "name": period.name,
                    "isDateQuery": period.isDateQuery,
                    "rangeText": "\(startText) 至 \(endText)",
                    "totalUSD": totalUSD,
                    "totalUSDText": CodexTokenPricing.dollars(period.estimatedUSD),
                    "uncachedUSD": decimalDouble(totalUncachedUSD),
                    "cachedUSD": decimalDouble(totalCachedUSD),
                    "cacheWriteUSD": decimalDouble(totalCacheWriteUSD),
                    "outputUSD": decimalDouble(totalOutputUSD),
                    "reasoningUSD": decimalDouble(totalReasoningUSD),
                    "totalTokens": totalAmounts.total,
                    "inputTokens": totalAmounts.input,
                    "uncachedTokens": totalAmounts.uncached ?? max(0, totalAmounts.input - (totalAmounts.cached ?? 0) - (totalAmounts.cacheWrite ?? 0)),
                    "cachedTokens": totalAmounts.cached ?? 0,
                    "cacheWriteTokens": totalAmounts.cacheWrite ?? 0,
                    "outputTokens": totalAmounts.output,
                    "reasoningTokens": totalAmounts.reasoning ?? 0,
                    "cacheHitRate": cacheHitRate,
                    "avgTokPerSec": avgTokPerSec,
                    "speedSamples": totalSamples,
                    "totalRequests": totalRequests,
                    "models": modelsPayload,
                    "daily": dailyPayload
                ])
            }
        }

        var result: [String: Any] = [
            "id": input.id,
            "name": input.name,
            "buckets": bucketsPayload,
            "periods": periodsPayload,
            "timeZone": timeZone,
            "updatedText": updatedText,
            "deviceScope": deviceScope,
            "syncMessage": syncMessage
        ]
        if let qUpdated = input.quotaUpdated {
            result["quotaUpdated"] = iso.string(from: qUpdated)
        }
        if let err = input.error {
            result["error"] = err
        }
        return result
    }

    // MARK: - Self-Contained Zero-Server Live HTML Template

    private static func dashboardHTML(initialJSON: String) -> String {
        return """
        <!DOCTYPE html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>AI Subscription Bar · 用量与额度面板</title>
        <style>
        :root {
          --bg: #f3f5f9;
          --bg-grad-1: rgba(56, 189, 148, 0.10);
          --bg-grad-2: rgba(59, 130, 246, 0.10);
          --card: rgba(255, 255, 255, 0.78);
          --card-border: rgba(15, 23, 42, 0.08);
          --card-shadow: 0 8px 28px rgba(15, 23, 42, 0.06);
          --text: #0f172a;
          --muted: #64748b;
          --subtle: rgba(15, 23, 42, 0.05);
          --track: rgba(15, 23, 42, 0.07);
          --accent: #0ea5e9;
          --accent-bg: rgba(14, 165, 233, 0.12);
          --green: #22c55e;
          --amber: #f59e0b;
          --red: #ef4444;
          --pill-bg: rgba(255, 255, 255, 0.92);
          --tooltip-bg: rgba(15, 23, 42, 0.92);
          --tooltip-text: #f8fafc;
        }
        @media (prefers-color-scheme: dark) {
          :root {
            --bg: #0b101b;
            --bg-grad-1: rgba(52, 211, 153, 0.10);
            --bg-grad-2: rgba(56, 189, 248, 0.12);
            --card: rgba(22, 30, 46, 0.76);
            --card-border: rgba(255, 255, 255, 0.09);
            --card-shadow: 0 12px 32px rgba(0, 0, 0, 0.35);
            --text: #f1f5f9;
            --muted: #94a3b8;
            --subtle: rgba(255, 255, 255, 0.05);
            --track: rgba(255, 255, 255, 0.09);
            --accent: #38bdf8;
            --accent-bg: rgba(56, 189, 248, 0.16);
            --pill-bg: rgba(255, 255, 255, 0.14);
            --tooltip-bg: rgba(2, 6, 23, 0.96);
            --tooltip-text: #f8fafc;
          }
        }
        * { box-sizing: border-box; }
        body {
          margin: 0;
          font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", "SF Pro Text", "PingFang SC", sans-serif;
          color: var(--text);
          background:
            radial-gradient(900px 500px at 10% -10%, var(--bg-grad-1), transparent 60%),
            radial-gradient(800px 500px at 90% 0%, var(--bg-grad-2), transparent 60%),
            var(--bg);
          min-height: 100vh;
          -webkit-font-smoothing: antialiased;
        }
        .wrap { max-width: 1180px; margin: 0 auto; padding: 28px 24px 56px; }
        .topbar {
          display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between;
          gap: 14px; margin-bottom: 22px;
        }
        .brand h1 { margin: 0; font-size: 24px; font-weight: 700; letter-spacing: -0.02em; }
        .brand .sub { margin-top: 4px; font-size: 12.5px; color: var(--muted); display: flex; gap: 10px; align-items: center; flex-wrap: wrap; }
        .live-dot {
          display: inline-block; width: 8px; height: 8px; border-radius: 50%;
          background: var(--green); box-shadow: 0 0 0 3px rgba(34, 197, 94, 0.22);
          animation: pulse 2.2s infinite;
        }
        @keyframes pulse { 0%, 100% { opacity: 1; } 50% { opacity: 0.45; } }
        .controls { display: flex; flex-wrap: wrap; gap: 10px; align-items: center; }
        .seg {
          display: inline-flex; padding: 3px; border-radius: 12px;
          background: var(--subtle); border: 1px solid var(--card-border);
        }
        .seg button {
          border: 0; background: transparent; color: var(--muted);
          font-size: 13px; font-weight: 600; padding: 6px 14px; border-radius: 9px;
          cursor: pointer; transition: all 0.18s ease;
        }
        .seg button.active {
          background: var(--pill-bg); color: var(--text);
          box-shadow: 0 2px 8px rgba(0, 0, 0, 0.08);
        }
        .card {
          background: var(--card);
          backdrop-filter: blur(18px); -webkit-backdrop-filter: blur(18px);
          border: 1px solid var(--card-border);
          border-radius: 18px; padding: 18px 20px;
          box-shadow: var(--card-shadow);
        }
        .kpi-grid {
          display: grid; grid-template-columns: repeat(4, minmax(0, 1fr));
          gap: 14px; margin-bottom: 16px;
        }
        .kpi-label { font-size: 12px; color: var(--muted); font-weight: 500; }
        .kpi-val {
          font-size: 28px; font-weight: 700; margin-top: 6px;
          font-variant-numeric: tabular-nums; letter-spacing: -0.02em;
        }
        .kpi-sub { font-size: 12px; color: var(--muted); margin-top: 6px; line-height: 1.45; }
        .quota-grid {
          display: grid; grid-template-columns: repeat(auto-fit, minmax(260px, 1fr));
          gap: 14px; margin-bottom: 16px;
        }
        .quota-head { display: flex; align-items: center; justify-content: space-between; margin-bottom: 10px; }
        .quota-title { font-size: 14px; font-weight: 700; }
        .badge {
          font-size: 11px; font-weight: 600; padding: 2px 9px; border-radius: 999px;
          background: var(--accent-bg); color: var(--accent);
        }
        .q-row { margin-top: 10px; }
        .q-row-top { display: flex; justify-content: space-between; align-items: baseline; font-size: 12.5px; margin-bottom: 5px; }
        .q-pct { font-size: 16px; font-weight: 700; font-variant-numeric: tabular-nums; }
        .q-track { height: 8px; border-radius: 999px; background: var(--track); overflow: hidden; }
        .q-fill { height: 100%; border-radius: 999px; transition: width 0.35s ease; }
        .q-reset { font-size: 11px; color: var(--muted); margin-top: 4px; }
        .charts-grid {
          display: grid; grid-template-columns: repeat(2, minmax(0, 1fr));
          gap: 16px; margin-bottom: 16px;
        }
        .card-head {
          display: flex; align-items: center; justify-content: space-between;
          gap: 10px; margin-bottom: 14px;
        }
        .card-head h2 { margin: 0; font-size: 15px; font-weight: 700; }
        .card-head .hint { font-size: 12px; color: var(--muted); }
        .donut-wrap { display: flex; align-items: center; gap: 20px; flex-wrap: wrap; }
        .legend { flex: 1; min-width: 190px; display: flex; flex-direction: column; gap: 8px; }
        .legend-row {
          display: flex; align-items: center; justify-content: space-between;
          gap: 8px; font-size: 12.5px; padding: 4px 6px; border-radius: 8px;
          transition: background 0.15s;
        }
        .legend-row:hover { background: var(--subtle); }
        .legend-left { display: flex; align-items: center; gap: 8px; min-width: 0; }
        .swatch { width: 10px; height: 10px; border-radius: 3px; flex-shrink: 0; }
        .legend-name { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
        .legend-val { font-variant-numeric: tabular-nums; font-weight: 600; white-space: nowrap; }
        .legend-pct { color: var(--muted); font-weight: 500; margin-left: 6px; font-size: 11.5px; }
        .stack-legend { display: flex; gap: 14px; flex-wrap: wrap; font-size: 11.5px; color: var(--muted); margin-bottom: 10px; }
        .stack-legend span { display: inline-flex; align-items: center; gap: 5px; }
        .bar-list { display: flex; flex-direction: column; gap: 11px; }
        .bar-item-top { display: flex; justify-content: space-between; font-size: 12.5px; margin-bottom: 4px; gap: 8px; }
        .bar-name { font-weight: 600; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
        .bar-meta { color: var(--muted); font-variant-numeric: tabular-nums; white-space: nowrap; }
        .stack-track { height: 11px; border-radius: 999px; background: var(--track); overflow: hidden; display: flex; }
        .stack-seg { height: 100%; transition: width 0.3s ease; }
        .table-wrap { overflow-x: auto; }
        table { width: 100%; border-collapse: collapse; font-size: 12.5px; font-variant-numeric: tabular-nums; }
        th, td { padding: 10px 10px; text-align: right; border-bottom: 1px solid var(--card-border); white-space: nowrap; }
        th:first-child, td:first-child { text-align: left; }
        th {
          font-size: 11.5px; font-weight: 600; color: var(--muted);
          cursor: pointer; user-select: none;
        }
        th:hover { color: var(--text); }
        tr:last-child td { border-bottom: 0; }
        .empty { text-align: center; padding: 36px 16px; color: var(--muted); font-size: 13.5px; }
        .tooltip {
          position: fixed; pointer-events: none; z-index: 99; opacity: 0;
          background: var(--tooltip-bg); color: var(--tooltip-text);
          padding: 8px 11px; border-radius: 10px; font-size: 12px; line-height: 1.5;
          box-shadow: 0 8px 24px rgba(0, 0, 0, 0.25); transition: opacity 0.12s;
        }
        @media (max-width: 900px) {
          .kpi-grid { grid-template-columns: repeat(2, minmax(0, 1fr)); }
          .charts-grid { grid-template-columns: 1fr; }
        }
        </style>
        </head>
        <body>
        <div class="wrap">
          <div class="topbar">
            <div class="brand">
              <h1>AI Subscription Bar · 额度与用量面板</h1>
              <div class="sub">
                <span><span class="live-dot"></span> 实时渲染（本地直读，无后台服务）</span>
                <span id="metaLine">正在加载…</span>
              </div>
            </div>
            <div class="controls">
              <div class="seg" id="providerTabs"></div>
              <div class="seg" id="periodTabs"></div>
            </div>
          </div>

          <div class="kpi-grid" id="kpiGrid"></div>
          <div class="quota-grid" id="quotaGrid"></div>

          <div class="charts-grid">
            <div class="card">
              <div class="card-head">
                <h2>模型费用占比</h2>
                <span class="hint" id="donutHint">按估算 USD</span>
              </div>
              <div id="donutChart"></div>
            </div>

            <div class="card">
              <div class="card-head">
                <h2>每日消耗趋势</h2>
                <div class="seg" id="trendMetricTabs">
                  <button data-metric="usd" class="active">费用 USD</button>
                  <button data-metric="tokens">Token</button>
                </div>
              </div>
              <div id="trendChart"></div>
            </div>

            <div class="card">
              <div class="card-head">
                <h2>Token 结构拆分</h2>
                <span class="hint">输入 / 缓存 / 输出</span>
              </div>
              <div class="stack-legend">
                <span><i class="swatch" style="background:#3b82f6"></i>未缓存输入</span>
                <span><i class="swatch" style="background:#34d399"></i>缓存命中</span>
                <span><i class="swatch" style="background:#a78bfa"></i>缓存写入</span>
                <span><i class="swatch" style="background:#f59e0b"></i>输出（含推理）</span>
              </div>
              <div id="tokenStackChart"></div>
            </div>

            <div class="card">
              <div class="card-head">
                <h2>输出速率对比（tok/s avg）</h2>
                <span class="hint">端到端平均速率</span>
              </div>
              <div id="speedChart"></div>
            </div>
          </div>

          <div class="card">
            <div class="card-head">
              <h2>模型完整明细</h2>
              <span class="hint">点击表头可排序</span>
            </div>
            <div class="table-wrap" id="modelTable"></div>
          </div>
        </div>
        <div class="tooltip" id="tooltip"></div>

        <script>
        const PALETTE = ['#3b82f6','#10b981','#f59e0b','#8b5cf6','#ec4899','#06b6d4','#f97316','#84cc16'];
        let state = {
          payload: \(initialJSON),
          providerId: null,
          periodName: null,
          trendMetric: 'usd',
          sortKey: 'usd',
          sortDir: -1
        };
        let lastGeneratedAt = state.payload && state.payload.generatedAt || '';

        const fmtInt = n => Math.round(n || 0).toLocaleString('en-US');
        const fmtCompact = n => {
          const v = Number(n || 0);
          if (v >= 1e9) return (v / 1e9).toFixed(2) + 'B';
          if (v >= 1e6) return (v / 1e6).toFixed(2) + 'M';
          if (v >= 1e3) return (v / 1e3).toFixed(1) + 'K';
          return String(Math.round(v));
        };
        const fmtUSD = v => {
          const n = Number(v || 0);
          if (n > 0 && n < 0.005) return '<$0.01';
          return '$' + n.toFixed(2);
        };
        const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));

        function quotaColor(remaining) {
          const p = Math.max(0, Math.min(100, remaining)) / 100;
          const lerp = (a, b, t) => a.map((x, i) => Math.round((x + (b[i] - x) * t) * 255));
          const g = [0.34, 0.84, 0.56], y = [0.96, 0.72, 0.24], r = [0.94, 0.30, 0.32];
          const rgb = p >= 0.45 ? lerp(g, y, (1 - p) / 0.55) : lerp(y, r, (0.45 - p) / 0.45);
          return `rgb(${rgb[0]},${rgb[1]},${rgb[2]})`;
        }

        const tooltipEl = document.getElementById('tooltip');
        function showTip(e, html) {
          tooltipEl.innerHTML = html;
          tooltipEl.style.opacity = '1';
          const x = Math.min(window.innerWidth - 260, e.clientX + 14);
          const y = Math.min(window.innerHeight - 120, e.clientY + 14);
          tooltipEl.style.left = x + 'px';
          tooltipEl.style.top = y + 'px';
        }
        function hideTip() { tooltipEl.style.opacity = '0'; }

        function currentProvider() {
          const list = (state.payload && state.payload.providers) || [];
          if (!state.providerId) state.providerId = state.payload.activeProvider || (list[0] && list[0].id);
          return list.find(p => p.id === state.providerId) || list[0];
        }

        function currentPeriod(provider) {
          const periods = (provider && provider.periods) || [];
          if (!periods.length) return null;
          let found = periods.find(p => p.name === state.periodName);
          if (!found) {
            found = periods.find(p => p.name === '当前周额度') || periods[0];
            state.periodName = found.name;
          }
          return found;
        }

        function render() {
          const provider = currentProvider();
          if (!provider) return;
          const period = currentPeriod(provider);

          // Meta
          const metaParts = [
            `来源：${provider.deviceScope || '本机'}`,
            provider.updatedText ? `更新于 ${provider.updatedText}` : '',
            period ? `区间：${period.rangeText}` : '',
            provider.timeZone ? `时区：${provider.timeZone}` : ''
          ].filter(Boolean);
          document.getElementById('metaLine').textContent = metaParts.join(' · ');

          // Provider tabs
          const pTabs = document.getElementById('providerTabs');
          pTabs.innerHTML = (state.payload.providers || []).map(p =>
            `<button data-id="${esc(p.id)}" class="${p.id === provider.id ? 'active' : ''}">${esc(p.name)}</button>`
          ).join('');
          pTabs.querySelectorAll('button').forEach(btn => btn.onclick = () => {
            state.providerId = btn.dataset.id;
            state.periodName = null;
            render();
          });

          // Period tabs
          const tTabs = document.getElementById('periodTabs');
          tTabs.innerHTML = (provider.periods || []).map(p =>
            `<button data-name="${esc(p.name)}" class="${period && p.name === period.name ? 'active' : ''}">${esc(p.name)}</button>`
          ).join('');
          tTabs.querySelectorAll('button').forEach(btn => btn.onclick = () => {
            state.periodName = btn.dataset.name;
            render();
          });

          renderKPIs(period);
          renderQuotas(provider);
          renderDonut(period);
          renderTrend(period);
          renderTokenStack(period);
          renderSpeed(period);
          renderTable(period);
        }

        function renderKPIs(period) {
          const el = document.getElementById('kpiGrid');
          if (!period) {
            el.innerHTML = '<div class="card empty" style="grid-column:1/-1">暂无用量数据</div>';
            return;
          }
          const cachePct = (period.cacheHitRate * 100).toFixed(1) + '%';
          const speed = typeof period.avgTokPerSec === 'number' ? period.avgTokPerSec.toFixed(1) + ' tok/s' : '—';
          el.innerHTML = `
            <div class="card">
              <div class="kpi-label">总费用（${esc(period.name)}）</div>
              <div class="kpi-val">${esc(period.totalUSDText || fmtUSD(period.totalUSD))}</div>
              <div class="kpi-sub">输入 ${fmtUSD(period.uncachedUSD + period.cachedUSD + period.cacheWriteUSD)} · 输出 ${fmtUSD(period.outputUSD)}</div>
            </div>
            <div class="card">
              <div class="kpi-label">总 Token 消耗</div>
              <div class="kpi-val">${fmtCompact(period.totalTokens)}</div>
              <div class="kpi-sub">${fmtInt(period.totalTokens)} tokens · ${fmtInt(period.totalRequests)} 次请求</div>
            </div>
            <div class="card">
              <div class="kpi-label">输入缓存命中率</div>
              <div class="kpi-val">${cachePct}</div>
              <div class="kpi-sub">命中 ${fmtCompact(period.cachedTokens)} / 总输入 ${fmtCompact(period.inputTokens)}</div>
            </div>
            <div class="card">
              <div class="kpi-label">加权输出速率</div>
              <div class="kpi-val">${speed}</div>
              <div class="kpi-sub">有效测速 ${fmtInt(period.speedSamples)} / ${fmtInt(period.totalRequests)} 次 · 输出 ${fmtCompact(period.outputTokens)}</div>
            </div>`;
        }

        function renderQuotas(provider) {
          const el = document.getElementById('quotaGrid');
          const buckets = provider.buckets || [];
          if (!buckets.length) { el.innerHTML = ''; return; }
          el.innerHTML = buckets.map(b => `
            <div class="card">
              <div class="quota-head">
                <span class="quota-title">${esc(b.name)}</span>
                ${b.plan ? `<span class="badge">${esc(b.plan)}</span>` : ''}
              </div>
              ${(b.windows || []).map(w => `
                <div class="q-row">
                  <div class="q-row-top">
                    <span>${esc(w.label)}</span>
                    <span class="q-pct" style="color:${w.remaining <= 15 ? quotaColor(w.remaining) : 'inherit'}">${w.remaining}%</span>
                  </div>
                  <div class="q-track">
                    <div class="q-fill" style="width:${w.remaining}%;background:linear-gradient(90deg,${quotaColor(Math.min(100, w.remaining + 18))},${quotaColor(w.remaining)})"></div>
                  </div>
                  <div class="q-reset">${w.resetText ? esc(w.resetText) + ' 重置' : '重置时间暂不可用'}</div>
                </div>`).join('')}
            </div>`).join('');
        }

        function renderDonut(period) {
          const el = document.getElementById('donutChart');
          const models = (period && period.models || []).filter(m => m.usd > 0);
          if (!models.length) {
            el.innerHTML = '<div class="empty">当前区间暂无计价模型费用</div>';
            return;
          }
          const total = models.reduce((s, m) => s + m.usd, 0);
          const size = 180, r = 64, cx = 90, cy = 90, C = 2 * Math.PI * r;
          let offset = 0;
          const circles = models.map((m, i) => {
            const frac = total > 0 ? m.usd / total : 0;
            const len = Math.max(0.5, frac * C);
            const color = PALETTE[i % PALETTE.length];
            const seg = `<circle cx="${cx}" cy="${cy}" r="${r}" fill="none" stroke="${color}" stroke-width="22"
              stroke-dasharray="${len} ${C}" stroke-dashoffset="${-offset}"
              data-idx="${i}" style="cursor:pointer;transition:opacity .15s" />`;
            offset += len;
            return seg;
          }).join('');
          el.innerHTML = `
            <div class="donut-wrap">
              <svg width="${size}" height="${size}" viewBox="0 0 ${size} ${size}" style="flex-shrink:0">
                <g transform="rotate(-90 ${cx} ${cy})">${circles}</g>
                <text x="${cx}" y="${cy - 4}" text-anchor="middle" fill="var(--text)" font-size="18" font-weight="700">${esc(period.totalUSDText || fmtUSD(total))}</text>
                <text x="${cx}" y="${cy + 15}" text-anchor="middle" fill="var(--muted)" font-size="11">${models.length} 个模型</text>
              </svg>
              <div class="legend">
                ${models.slice(0, 8).map((m, i) => {
                  const pct = total > 0 ? (m.usd / total * 100).toFixed(1) : '0.0';
                  return `<div class="legend-row">
                    <span class="legend-left"><i class="swatch" style="background:${PALETTE[i % PALETTE.length]}"></i><span class="legend-name">${esc(m.name)}</span></span>
                    <span class="legend-val">${esc(m.usdText)}<span class="legend-pct">${pct}%</span></span>
                  </div>`;
                }).join('')}
              </div>
            </div>`;
          el.querySelectorAll('circle[data-idx]').forEach(c => {
            const m = models[Number(c.dataset.idx)];
            c.onmousemove = e => showTip(e, `<b>${esc(m.name)}</b><br>费用：${esc(m.usdText)} (${(m.usd/total*100).toFixed(1)}%)<br>总 Token：${fmtInt(m.totalTokens)}`);
            c.onmouseleave = hideTip;
          });
        }

        function renderTrend(period) {
          const el = document.getElementById('trendChart');
          const days = (period && period.daily) || [];
          if (!days.length) {
            el.innerHTML = '<div class="empty">当前区间暂无按日趋势记录</div>';
            return;
          }
          const isUSD = state.trendMetric === 'usd';
          const vals = days.map(d => isUSD ? d.usd : d.totalTokens);
          const maxVal = Math.max(...vals, isUSD ? 0.01 : 1);
          const W = 500, H = 190, padL = 12, padR = 12, padT = 22, padB = 28;
          const chartW = W - padL - padR, chartH = H - padT - padB;
          const gap = Math.min(14, Math.max(4, chartW / days.length * 0.28));
          const barW = Math.min(48, Math.max(10, (chartW - gap * (days.length - 1)) / days.length));
          const totalBarsW = barW * days.length + gap * (days.length - 1);
          const startX = padL + (chartW - totalBarsW) / 2;

          const bars = days.map((d, i) => {
            const v = vals[i];
            const h = Math.max(4, (v / maxVal) * chartH);
            const x = startX + i * (barW + gap);
            const y = padT + chartH - h;
            const shortDate = d.date.slice(5);
            const valLabel = isUSD ? d.usdText : fmtCompact(v);
            return `
              <g data-day="${i}" style="cursor:pointer">
                <rect x="${x}" y="${y}" width="${barW}" height="${h}" rx="6" fill="url(#barGrad)" />
                <text x="${x + barW/2}" y="${y - 6}" text-anchor="middle" fill="var(--muted)" font-size="10.5">${esc(valLabel)}</text>
                <text x="${x + barW/2}" y="${H - 8}" text-anchor="middle" fill="var(--muted)" font-size="10.5">${esc(shortDate)}</text>
              </g>`;
          }).join('');

          el.innerHTML = `
            <svg viewBox="0 0 ${W} ${H}" width="100%" height="${H}" style="display:block">
              <defs>
                <linearGradient id="barGrad" x1="0" y1="0" x2="0" y2="1">
                  <stop offset="0%" stop-color="#38bdf8" />
                  <stop offset="100%" stop-color="#3b82f6" />
                </linearGradient>
              </defs>
              <line x1="${padL}" y1="${padT + chartH}" x2="${W - padR}" y2="${padT + chartH}" stroke="var(--card-border)" />
              ${bars}
            </svg>`;
          el.querySelectorAll('g[data-day]').forEach(g => {
            const d = days[Number(g.dataset.day)];
            g.onmousemove = e => showTip(e, `<b>${esc(d.date)}</b><br>费用：${esc(d.usdText)}<br>总 Token：${fmtInt(d.totalTokens)}<br>请求：${fmtInt(d.requests)} 次`);
            g.onmouseleave = hideTip;
          });
        }

        function renderTokenStack(period) {
          const el = document.getElementById('tokenStackChart');
          const models = (period && period.models || []).slice().sort((a, b) => b.totalTokens - a.totalTokens).slice(0, 7);
          if (!models.length) {
            el.innerHTML = '<div class="empty">暂无 Token 明细</div>';
            return;
          }
          const maxT = Math.max(...models.map(m => m.totalTokens), 1);
          el.innerHTML = '<div class="bar-list">' + models.map((m, idx) => {
            const scale = m.totalTokens / maxT * 100;
            const tot = Math.max(1, m.totalTokens);
            const pUnc = (m.uncached / tot) * scale;
            const pCac = (m.cached / tot) * scale;
            const pWr  = (m.cacheWrite / tot) * scale;
            const pOut = (m.output / tot) * scale;
            return `<div class="bar-item" data-stack="${idx}">
              <div class="bar-item-top">
                <span class="bar-name">${esc(m.name)}</span>
                <span class="bar-meta">${fmtCompact(m.totalTokens)}（缓存 ${m.input > 0 ? Math.round(m.cached / m.input * 100) : 0}%）</span>
              </div>
              <div class="stack-track">
                <div class="stack-seg" style="width:${pUnc}%;background:#3b82f6"></div>
                <div class="stack-seg" style="width:${pCac}%;background:#34d399"></div>
                <div class="stack-seg" style="width:${pWr}%;background:#a78bfa"></div>
                <div class="stack-seg" style="width:${pOut}%;background:#f59e0b"></div>
              </div>
            </div>`;
          }).join('') + '</div>';
          el.querySelectorAll('[data-stack]').forEach(row => {
            const m = models[Number(row.dataset.stack)];
            row.onmousemove = e => showTip(e, `<b>${esc(m.name)}</b><br>未缓存输入：${fmtInt(m.uncached)}<br>缓存命中：${fmtInt(m.cached)}<br>缓存写入：${fmtInt(m.cacheWrite)}<br>输出：${fmtInt(m.output)}（推理 ${fmtInt(m.reasoning)}）`);
            row.onmouseleave = hideTip;
          });
        }

        function renderSpeed(period) {
          const el = document.getElementById('speedChart');
          const models = (period && period.models || []).filter(m => typeof m.tokPerSec === 'number').sort((a, b) => b.tokPerSec - a.tokPerSec).slice(0, 7);
          if (!models.length) {
            el.innerHTML = '<div class="empty">当前区间暂无有效测速样本</div>';
            return;
          }
          const maxS = Math.max(...models.map(m => m.tokPerSec), 1);
          el.innerHTML = '<div class="bar-list">' + models.map((m, i) => `
            <div>
              <div class="bar-item-top">
                <span class="bar-name">${esc(m.name)}</span>
                <span class="bar-meta"><b>${m.tokPerSec.toFixed(1)} tok/s</b> · ${m.samples}/${m.requests} 次</span>
              </div>
              <div class="q-track">
                <div class="q-fill" style="width:${(m.tokPerSec / maxS * 100).toFixed(1)}%;background:linear-gradient(90deg,#34d399,${PALETTE[i % PALETTE.length]})"></div>
              </div>
            </div>`).join('') + '</div>';
        }

        function renderTable(period) {
          const el = document.getElementById('modelTable');
          const models = (period && period.models || []).slice();
          if (!models.length) {
            el.innerHTML = '<div class="empty">当前区间暂无模型调用记录</div>';
            return;
          }
          models.sort((a, b) => {
            const av = a[state.sortKey] ?? -1, bv = b[state.sortKey] ?? -1;
            if (typeof av === 'string') return av.localeCompare(bv) * state.sortDir;
            return (av - bv) * state.sortDir;
          });
          const cols = [
            ['name', '模型'], ['usd', '估算费用'], ['totalTokens', '总 Token'],
            ['input', '输入'], ['cached', '缓存命中'], ['output', '输出'],
            ['reasoning', '其中推理'], ['tokPerSec', 'tok/s avg'], ['requests', '请求数']
          ];
          el.innerHTML = `
            <table>
              <thead><tr>${cols.map(([k, label]) =>
                `<th data-sort="${k}">${label}${state.sortKey === k ? (state.sortDir < 0 ? ' ↓' : ' ↑') : ''}</th>`
              ).join('')}</tr></thead>
              <tbody>${models.map(m => `
                <tr>
                  <td><b>${esc(m.name)}</b></td>
                  <td><b>${esc(m.usdText)}</b></td>
                  <td>${fmtInt(m.totalTokens)}</td>
                  <td>${fmtInt(m.input)}</td>
                  <td>${fmtInt(m.cached)}</td>
                  <td>${fmtInt(m.output)}</td>
                  <td>${fmtInt(m.reasoning)}</td>
                  <td>${typeof m.tokPerSec === 'number' ? m.tokPerSec.toFixed(1) : '—'}</td>
                  <td>${fmtInt(m.requests)}</td>
                </tr>`).join('')}</tbody>
            </table>`;
          el.querySelectorAll('th[data-sort]').forEach(th => th.onclick = () => {
            const k = th.dataset.sort;
            if (state.sortKey === k) state.sortDir *= -1;
            else { state.sortKey = k; state.sortDir = k === 'name' ? 1 : -1; }
            renderTable(period);
          });
        }

        document.querySelectorAll('#trendMetricTabs button').forEach(btn => btn.onclick = () => {
          state.trendMetric = btn.dataset.metric;
          document.querySelectorAll('#trendMetricTabs button').forEach(b => b.classList.toggle('active', b === btn));
          renderTrend(currentPeriod(currentProvider()));
        });

        window.__onCodexHelperData = function(newPayload) {
          if (!newPayload) return;
          if (newPayload.generatedAt && newPayload.generatedAt === lastGeneratedAt) return;
          lastGeneratedAt = newPayload.generatedAt || '';
          state.payload = newPayload;
          render();
        };

        // Live zero-server refresh via local sibling data.js (no CORS issues on file://)
        function pollDataJS() {
          if (document.visibilityState !== 'visible') return;
          const s = document.createElement('script');
          s.src = 'data.js?t=' + Date.now();
          s.async = true;
          s.onload = () => s.remove();
          s.onerror = () => s.remove();
          document.head.appendChild(s);
        }
        render();
        setInterval(pollDataJS, 5000);
        document.addEventListener('visibilitychange', () => { if (document.visibilityState === 'visible') pollDataJS(); });
        </script>
        </body>
        </html>
        """
    }
}
