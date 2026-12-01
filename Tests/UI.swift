import AppKit

@main
struct UICheck {
    static func main() throws {
        try GoogleAIQuotaSelfTest.run()
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        let defaults = UserDefaults(suiteName: "local.aisubscriptionbar.ui-check")!
        defaults.setVolatileDomain(["workBuddyEnabled": false, "openCodexEnabled": false,
                                   "usageCloudEnabled": false],
                                  forName: UserDefaults.argumentDomain)
        delegate.featureDefaults = defaults
        delegate.showSettings()
        delegate.showTokenDateRange()
        let settings = delegate.settingsWindow!
        precondition([delegate.workBuddyEnabledButton,
                      delegate.openCodexEnabledButton, delegate.usageCloudEnabledButton].allSatisfy {
            $0?.state == .off && $0?.action == #selector(AppDelegate.settingsChanged)
        })
        delegate.settingsSaveButton?.isEnabled = false
        delegate.settingsChanged()
        precondition(delegate.settingsSaveButton?.isEnabled == true)
        let dateWindow = app.windows.first { $0.title == "按日期查询用量" }!
        let pickers = dateWindow.contentView!.subviews.compactMap { $0 as? NSDatePicker }
        precondition(pickers.count == 2 && pickers.allSatisfy { $0.maxDate != nil })
        for rawPlan in ["prolite", "pro_lite", "ProLite"] {
            let heading = quotaHeading("Codex", plan: rawPlan)
            let fields = heading.subviews.compactMap { $0 as? NSTextField }
            precondition(fields.map(\.stringValue) == ["Codex", "ProLite"])
            precondition(fields[0].font!.pointSize > fields[1].font!.pointSize)
        }
        precondition(quotaHeading("Codex", plan: nil).subviews.count == 1)
        let warning = "⚠ 无法读取额度，请确认 Codex 已使用 ChatGPT 账户登录"
        precondition(quotaHeading("Codex", plan: "prolite").subviews[0].frame.minX == 14)
        precondition(menuInfo("提示").subviews[0].frame.minX == 14)
        let shortInfo = menuInfo("显示上次结果，请刷新后确认")
        let longInfo = menuInfo(warning)
        precondition(longInfo.frame.width == shortInfo.frame.width)
        precondition(longInfo.frame.height > shortInfo.frame.height)
        precondition((longInfo.subviews.first as? NSTextField)?.stringValue == warning)
        func menuWidth(_ view: NSView) -> CGFloat {
            let menu = NSMenu()
            let item = NSMenuItem()
            item.view = view
            menu.addItem(item)
            return menu.size.width
        }
        precondition(menuWidth(longInfo) == menuWidth(shortInfo), "Long warnings must not widen the menu")
        let now = Date()
        delegate.quota = Quota(rateLimits: Bucket(limitName: nil, primary: nil,
            secondary: Window(usedPercent: 6, windowDurationMins: 10080, resetsAt: now.addingTimeInterval(86400).timeIntervalSince1970),
            planType: "prolite"), rateLimitsByLimitId: nil)
        let week = delegate.quota!.weeklyRange()!
        let previous = CodexQuotaCycle(start: week.start.addingTimeInterval(-259200), end: week.start,
            reset: week.start.addingTimeInterval(345600), usedPercent: 100,
            observedAt: week.start.addingTimeInterval(-60), reconstructed: true)
        let custom = try CodexTokenUsageReader.dateRange(from: now.addingTimeInterval(-86400), through: now)
        let group = CodexTokenUsageGroup(model: "gpt-6.1-sol", tier: .fast)
        let amounts = CodexTokenAmounts(input: 100, output: 10)
        var periods = [("今日", DateInterval(start: now.addingTimeInterval(-3600), duration: 7200)),
                       ("当前周额度", week), ("上一轮额度", previous.interval), ("自选区间", custom)].map { name, range in
            var period = CodexTokenUsagePeriod(name: name, interval: range, isDateQuery: name == "自选区间")
            period.models[group] = amounts
            period.costs[group] = CodexTokenCosts(output: 1)
            period.models[CodexTokenUsageGroup(model: "unsupported-price", tier: .unknown)] = amounts
            let tiny = CodexTokenUsageGroup(model: "tiny-cost", tier: .standard)
            period.models[tiny] = amounts
            period.costs[tiny] = CodexTokenCosts(output: Decimal(1) / 1000)
            return period
        }
        periods.append(CodexTokenUsagePeriod(name: "零金额区间", interval: custom))
        let snapshot = CodexTokenUsageSnapshot(periods: periods, updated: now, timeZone: "Asia/Shanghai",
            unreadableFiles: 0, skippedEvents: 0,
            devices: [CodexUsageDevice(id: UUID().uuidString, name: "Test Mac", updated: now)],
            syncMessage: "iCloud · 已读取 2 台设备的数据", previousQuotaCycle: previous)
        defaults.setVolatileDomain(["workBuddyEnabled": false, "openCodexEnabled": false,
                                   "usageCloudEnabled": true],
                                  forName: UserDefaults.argumentDomain)
        delegate.setUsageForUICheck(snapshot, range: custom)
        delegate.status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        defer { NSStatusBar.system.removeStatusItem(delegate.status) }
        delegate.render()
        let menu = delegate.status.menu!
        let usageStart = menu.items.firstIndex { $0.title == "费用估算 · USD" }!
        let usageEnd = menu.items.firstIndex { $0.title == "清除日期查询" }!
        precondition(menu.items[usageEnd].action == #selector(AppDelegate.clearTokenDateRange))
        func noViewTooltips(_ view: NSView) {
            precondition(view.toolTip == nil, "An informational view must not cover the submenu")
            view.subviews.forEach(noViewTooltips)
        }
        func noMenuTooltips(_ item: NSMenuItem) {
            precondition(item.toolTip == nil, "Hover obscures statistics: \(item.title)")
            if let view = item.view { noViewTooltips(view) }
            item.submenu?.items.forEach(noMenuTooltips)
        }
        menu.items[usageStart...usageEnd].forEach(noMenuTooltips)
        precondition(!menu.items.contains { $0.title.hasPrefix("零金额区间") })
        for name in ["今日", "当前周额度", "上一轮额度", "自选区间"] {
            let item = menu.items.first { $0.title.hasPrefix(name) }!
            precondition(!item.submenu!.items.contains { $0.title.contains("unsupported-price") || $0.title.contains("tiny-cost") || $0.title.contains("$0.00") })
            let notes = item.submenu!.items.compactMap { ($0.view?.subviews.first as? NSTextField)?.stringValue }
            precondition(notes.contains { $0.contains("Asia/Shanghai") && $0.contains(" 至 ") }, "Keep the date range visible without hovering")
        }
        let source = menu.items.first { $0.title.hasPrefix("统计来源：") }!
        precondition(source.submenu!.items.contains { ($0.view?.subviews.first as? NSTextField)?.stringValue.hasPrefix("数据更新于 ") == true })
        let previousNotes = menu.items.first { $0.title.hasPrefix("上一轮额度") }!.submenu!.items.compactMap {
            ($0.view?.subviews.first as? NSTextField)?.stringValue
        }
        precondition(previousNotes.contains { $0.contains("已用 100%") })
        precondition(previousNotes.contains { $0.contains("周重置时间发生变更") })
        let intervalText = (menu.items.first { $0.title.hasPrefix("当前周额度") }!.submenu!.items.last!.view!.subviews.first as! NSTextField).stringValue
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            app.appearance = NSAppearance(named: appearance)
            let theme = appearance == .aqua ? "light" : "dark"
            for (name, view) in [("warning", menuInfo(warning)),
                                  ("sync-warning", menuInfo("⚠ iCloud 暂不可用，保留本机及已缓存的其他设备用量；部分用量尚未写入 iCloud，下次自动重试")),
                                  ("usage-interval", menuInfo(intervalText)),
                                  ("previous-quota", menuInfo(previousNotes.joined(separator: "\n"))),
                                  ("heading", quotaHeading("Codex", plan: "prolite")),
                                  ("heading-no-plan", quotaHeading("Codex", plan: nil)),
                                  ("settings", settings.contentView!), ("date", dateWindow.contentView!),
                                  ("quota", quotaRow(Window(usedPercent: 6, windowDurationMins: 10080, resetsAt: 1793659200), stale: false)),
                                  ("low", quotaRow(Window(usedPercent: 96, windowDurationMins: 300, resetsAt: nil), stale: false)),
                                  ("stale", quotaRow(Window(usedPercent: 0, windowDurationMins: 300, resetsAt: nil), stale: true)),
                                  ("switcher", providerSwitcherView(selected: .antigravity, providers: [.codex, .gemini, .antigravity], target: delegate, action: #selector(AppDelegate.selectProviderSegment(_:)))),
                                  ("switcher-5", providerSwitcherView(selected: .colab, providers: [.codex, .gemini, .antigravity, .colab, .workBuddy], target: delegate, action: #selector(AppDelegate.selectProviderSegment(_:)))),
                                  ("colab", colabQuotaRow(ColabQuota(currentBalance: 84.5, consumptionRateHourly: 1.96, activeAssignments: 1, subscriptionTier: "AI Pro", baselineUnits: 100, sourceLabel: "Colab"), stale: false))] {
                view.appearance = app.appearance
                view.layoutSubtreeIfNeeded()
                for child in view.subviews {
                    precondition(view.bounds.contains(child.frame), "Clipped view in \(name): \(child.frame)")
                    if let text = child as? NSTextField, !text.isEditable, text.preferredMaxLayoutWidth == 0 {
                        precondition(text.intrinsicContentSize.width <= text.frame.width + 1,
                                     "Truncated label in \(name): \(text.stringValue)")
                    }
                }
                let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.appearance!.performAsCurrentDrawingAppearance {
                    view.displayIfNeeded()
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                }
                let image = NSImage(size: view.bounds.size)
                image.lockFocus()
                (appearance == .aqua ? NSColor(white: 0.97, alpha: 1) : NSColor(white: 0.15, alpha: 1)).setFill()
                view.bounds.fill()
                NSImage(cgImage: bitmap.cgImage!, size: view.bounds.size).draw(in: view.bounds)
                image.unlockFocus()
                let composed = NSBitmapImageRep(data: image.tiffRepresentation!)!
                try composed.representation(using: .png, properties: [:])!.write(
                    to: URL(fileURLWithPath: ".build/ui-check/\(name)-\(theme).png"))
            }
        }
        delegate.clearTokenDateRange()
        let cleared = delegate.status.menu!
        precondition(!cleared.items.contains { $0.title == "清除日期查询" || $0.title.hasPrefix("自选区间") })
        precondition(["今日", "当前周额度", "上一轮额度"].allSatisfy { name in
            cleared.items.contains { $0.title.hasPrefix(name) }
        }, "Clearing a date query must preserve the quota periods")
        var overlapping = snapshot
        var sameCycleQuery = CodexTokenUsagePeriod(name: "同周期查询", interval: week, isDateQuery: true)
        sameCycleQuery.models[group] = amounts
        sameCycleQuery.costs[group] = CodexTokenCosts(output: 1)
        overlapping.periods.append(sameCycleQuery)
        delegate.setUsageForUICheck(overlapping, range: week)
        delegate.render()
        precondition(delegate.status.menu!.items.contains { $0.title.hasPrefix("同周期查询") })
        delegate.clearTokenDateRange()
        precondition(!delegate.status.menu!.items.contains { $0.title.hasPrefix("同周期查询") || $0.title.hasPrefix("自选区间") })
        precondition(delegate.status.menu!.items.contains { $0.title.hasPrefix("当前周额度") })
        defaults.setVolatileDomain(["workBuddyEnabled": true, "openCodexEnabled": false,
                                   "usageCloudEnabled": false],
                                  forName: UserDefaults.argumentDomain)
        delegate.workBuddyState = WorkBuddyAccountState(remaining: 2500, unit: "积分", checkedIn: true,
                                                        checkinActive: true, todayCredit: 10, streakDays: 3)
        delegate.selectProvider(.workBuddy)
        precondition(delegate.status.button?.attributedTitle.string == "credits\n2,500" || delegate.status.button?.attributedTitle.string == "credits\n2500",
                     "WorkBuddy tab must show remaining credits in status bar")
        precondition(!delegate.status.menu!.items.contains { $0.title.contains("Colab") },
                     "WorkBuddy tab must not show Colab")
        let workBuddyMore = delegate.status.menu!.items.first { $0.title == "更多…" }?.submenu
        let claudeImport = workBuddyMore?.item(withTitle: "导入 Claude Desktop 3P")
        precondition(claudeImport?.target === delegate && claudeImport?.action == #selector(AppDelegate.importClaudeDesktop3P))
        let t3Import = workBuddyMore?.item(withTitle: "导入到 T3 Code")
        precondition(t3Import?.target === delegate && t3Import?.action == #selector(AppDelegate.importWorkBuddyToT3Code))
        precondition(t3Import?.isEnabled == true)
        let moreTitles = workBuddyMore!.items.map(\.title)
        precondition(moreTitles.firstIndex(of: "导入 Claude Desktop 3P")! + 1 == moreTitles.firstIndex(of: "导入到 T3 Code")!, "T3 Code import sits next to the Claude Desktop import")
        delegate.t3CodeBusy = true
        delegate.render()
        precondition(delegate.status.menu!.items.first { $0.title == "更多…" }?.submenu?
            .items.contains { $0.title.hasPrefix("导入到 T3 Code") || $0.title.hasPrefix("正在导入到 T3 Code") } == true,
                      "Import stays reachable while running")
        let busyItem = delegate.status.menu!.items.first { $0.title == "更多…" }?.submenu?
            .items.first { $0.action == #selector(AppDelegate.importWorkBuddyToT3Code) }
        precondition(busyItem?.isEnabled == false, "Import is disabled while running")
        delegate.t3CodeBusy = false
        delegate.render()
        // Verify provider switching updates menu bar title dynamically and Colab only appears on Gemini/Antigravity
        delegate.geminiQuota = Quota(rateLimits: nil, rateLimitsByLimitId: [
            "gemini": Bucket(limitName: "Gemini",
                             primary: Window(usedPercent: 12, windowDurationMins: 300, resetsAt: now.addingTimeInterval(3600).timeIntervalSince1970),
                             secondary: Window(usedPercent: 25, windowDurationMins: 10080, resetsAt: now.addingTimeInterval(86400).timeIntervalSince1970),
                             planType: "AI Pro")
        ])
        delegate.geminiUpdated = now
        delegate.antigravityQuota = Quota(rateLimits: nil, rateLimitsByLimitId: [
            "00_gemini": Bucket(limitName: "Gemini Models",
                                primary: Window(usedPercent: 10, windowDurationMins: 300, resetsAt: nil),
                                secondary: Window(usedPercent: 20, windowDurationMins: 10080, resetsAt: nil),
                                planType: "AI Pro"),
            "01_claude": Bucket(limitName: "Claude and GPT models",
                                primary: Window(usedPercent: 55, windowDurationMins: 300, resetsAt: nil),
                                secondary: Window(usedPercent: 40, windowDurationMins: 10080, resetsAt: nil),
                                planType: nil)
        ])
        delegate.antigravityUpdated = now
        delegate.colabQuota = ColabQuota(currentBalance: 84.5, consumptionRateHourly: 1.96,
                                         activeAssignments: 1, subscriptionTier: "AI Pro",
                                         baselineUnits: 100, sourceLabel: "Colab")
        delegate.colabUpdated = now
        delegate.selectProvider(.gemini)
        precondition(delegate.status.button?.attributedTitle.string == "5h: 88%\n1w: 75%",
                     "Switching to Gemini must update status bar quota")
        precondition(delegate.status.menu!.items.contains { $0.title == "打开 Gemini 用量页" })
        precondition(!delegate.status.menu!.items.contains { $0.title.contains("刷新 Gemini") })
        precondition(!delegate.status.menu!.items.contains { $0.title.contains("Colab") })
        var agyPeriod = CodexTokenUsagePeriod(name: "今日", interval: DateInterval(start: now.addingTimeInterval(-3600), duration: 7200))
        let agyGroup = CodexTokenUsageGroup(model: "gemini-3.1-pro", tier: .standard)
        let agyAmounts = CodexTokenAmounts(input: 150_000, cached: 50_000, cacheWrite: 0, output: 10_000, reasoning: 4_000)
        agyPeriod.models[agyGroup] = agyAmounts
        agyPeriod.costs[agyGroup] = AntigravityPricing.breakdown(model: "gemini-3.1-pro", amounts: agyAmounts)
        delegate.setAntigravityUsageForUICheck(CodexTokenUsageSnapshot(periods: [agyPeriod], updated: now, timeZone: "Asia/Shanghai", unreadableFiles: 0, skippedEvents: 0))
        delegate.selectProvider(.antigravity)
        precondition(delegate.status.button?.attributedTitle.string == "5h: 90%\n1w: 80%",
                     "Switching to Antigravity must default to Gemini Models in status bar")
        precondition(delegate.status.menu!.items.contains { $0.title == "Show Gemini in Bar" && $0.state == .off && ($0.attributedTitle?.string.hasSuffix("✓") == true) })
        precondition(delegate.status.menu!.items.contains { $0.title == "Show Claude and GPT in Bar" && $0.state == .off && ($0.attributedTitle?.string.hasSuffix("✓") == false) })
        precondition(delegate.status.menu!.items.contains { $0.title == "额度面板…" })
        let otherBarItem = delegate.status.menu!.items.first { $0.title == "Show Claude and GPT in Bar" }!
        delegate.selectAntigravityStatusBarGroup(otherBarItem)
        precondition(delegate.status.button?.attributedTitle.string == "5h: 45%\n1w: 60%",
                     "Selecting Show Claude and GPT in Bar must show Claude & GPT windows in status bar")
        precondition(delegate.status.menu!.items.contains { $0.title == "费用估算 · USD" })
        precondition(delegate.status.menu!.items.contains { $0.title.hasPrefix("今日 · $0.33") })
        precondition(!delegate.status.menu!.items.contains { $0.title.contains("刷新 Antigravity") })
        precondition(!delegate.status.menu!.items.contains { $0.title.contains("Colab") })
        delegate.selectProvider(.colab)
        precondition(delegate.status.button?.attributedTitle.string == "CU\n84.5",
                     "Switching to Colab must show compute units in status bar")
        precondition(delegate.status.button?.image === providerStatusBarIcon(for: .gemini) || delegate.status.button?.image?.isTemplate == true)
        precondition(delegate.status.button?.imagePosition == .imageLeft)
        precondition(!delegate.status.menu!.items.contains { $0.title.contains("刷新 Colab") })
        delegate.selectProvider(.codex)
        precondition(delegate.status.button?.attributedTitle.string == "1w\n94%",
                     "Switching back to Codex must restore Codex status bar quota")
        precondition(delegate.status.button?.image === providerStatusBarIcon(for: .codex))
        precondition(delegate.status.button?.image?.isTemplate == true)
        precondition(!delegate.status.menu!.items.contains { $0.title.contains("Colab") },
                     "Codex tab must not show Colab")
        settings.close()
        dateWindow.close()
        print("PASS: light/dark UI, provider switching, Colab card, label bounds, previous quota, clearing dates, and no hover tooltips throughout usage menus")
    }
}
