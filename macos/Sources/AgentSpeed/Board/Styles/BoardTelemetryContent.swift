import AgentSpeedCore
import AgentSpeedOrbModel
import AppKit

/// Diagnostic desktop board (`.telemetry`): displays the focused session's real-time TPS, TTFT, context window
/// occupancy with 10-bucket composition bar, prompt cache efficiency & warm-TTL countdown, and top quota bars.
/// Strictly rasterized via cached `BoardContentItem` layers (zero idle redraws, zero background wakeups).
@MainActor
final class BoardTelemetryContent: BoardContentBuilding {
    let size: BoardSize
    let palette: BoardPalette
    let l10n: Localizer
    var reduceMotion = false

    init(size: BoardSize, dark: Bool, highContrast: Bool, l10n: Localizer) {
        self.size = size
        self.palette = BoardPalette(style: .telemetry, dark: dark, highContrast: highContrast)
        self.l10n = l10n
    }

    var wakeAt: TimeInterval? { nil }
    func climbsUntil(after now: TimeInterval) -> TimeInterval? { nil }

    private var side: CGFloat { CGFloat(size.side) }
    private var pad: CGFloat { size == .small ? 13 : size == .medium ? 15 : 17 }
    private var compact: Bool { size == .small }

    func layout(_ tick: BoardTick) -> BoardContentLayout {
        let tel = tick.telemetry ?? BoardTelemetryTick()
        let contentW = side - 2 * pad
        let theme = AnyHashable([AnyHashable(palette.dark), AnyHashable(palette.highContrast), AnyHashable(l10n.language.rawValue)])
        var items: [BoardContentItem] = []

        // 1. Header: focused session name + model + live speed
        let headerH: CGFloat = compact ? 44 : size == .medium ? 50 : 56
        let headerRect = CGRect(x: pad, y: pad - 1, width: contentW, height: headerH)
        let speedNumberRect = CGRect(x: headerRect.maxX - 90, y: headerRect.minY, width: 90, height: headerH)
        items.append(headerItem(tick: tick, tel: tel, frame: headerRect, theme: theme))

        // 2. KPI Bento Row: TTFT | Cache Hit | Context %
        let kpiGap: CGFloat = compact ? 6 : 8
        let kpiTop = headerRect.maxY + (compact ? 6 : 8)
        let kpiH: CGFloat = compact ? 44 : size == .medium ? 50 : 56
        let kpiRect = CGRect(x: pad, y: kpiTop, width: contentW, height: kpiH)
        items.append(kpiRowItem(tel: tel, frame: kpiRect, gap: kpiGap, theme: theme))

        // 3. Context Window & 10-Bucket Composition Card
        let footerH: CGFloat = 26
        let quotaCount = tel.quotas.count
        let quotaH: CGFloat = quotaCount == 0 ? 0 : (quotaCount == 1 ? (compact ? 24 : 28) : (compact ? 42 : 48))
        let quotaGap: CGFloat = quotaCount > 0 ? (compact ? 6 : 8) : 0
        let ctxTop = kpiRect.maxY + (compact ? 7 : 9)
        let ctxBottom = side - footerH - quotaH - quotaGap - (compact ? 6 : 8)
        let ctxRect = CGRect(x: pad, y: ctxTop, width: contentW, height: max(60, ctxBottom - ctxTop))
        items.append(contextCardItem(tel: tel, frame: ctxRect, theme: theme))

        // 4. Compact Quota Bars (top 1-2 windows)
        if quotaCount > 0 {
            let quotaRect = CGRect(x: pad, y: ctxRect.maxY + quotaGap, width: contentW, height: quotaH)
            items.append(quotaItem(quotas: tel.quotas, frame: quotaRect, theme: theme))
        }

        // 5. Footer: Today tokens, Cost, Peak
        let footerRect = CGRect(x: pad, y: side - footerH - 4, width: contentW, height: footerH)
        items.append(footerItem(tick: tick, frame: footerRect, theme: theme))

        return BoardContentLayout(items: items, groupRows: [:], number: speedNumberRect)
    }

    // MARK: - Section 1: Header

    private func headerItem(tick: BoardTick, tel: BoardTelemetryTick, frame: CGRect, theme: AnyHashable) -> BoardContentItem {
        let palette = self.palette, l10n = self.l10n, size = self.size
        let titleText = tel.sessionName ?? tick.title
        let subText = tel.sessionDetail ?? l10n("agents.context", tick.generating, tick.tools)
        let dotColor = tel.sessionSource.map { palette.source($0) } ?? palette.heat(max(0.1, tick.heat))
        let speedColor = tick.value > 0 ? palette.heatText(max(0.08, tick.heat)) : palette.ink2
        let speedSize: CGFloat = size == .small ? 22 : size == .medium ? 26 : 30
        let rev = AnyHashable([
            AnyHashable(titleText), AnyHashable(subText), AnyHashable(tick.valueText),
            AnyHashable(tel.sessionPhase.rawValue), AnyHashable(tel.sessionSource?.rawValue ?? ""),
            AnyHashable((tick.heat * 20).rounded()), theme,
        ])
        return BoardContentItem(key: "tel.header", frame: frame, motion: .none, revision: rev) { context, box in
            let speedLabel = BoardLabel(tick.valueText, BoardFont(size: speedSize, weight: .bold, tracking: -0.02, tabular: true), color: speedColor)
            let unitLabel = BoardLabel(l10n("unit.tokS"), BoardFont(size: 10.5, weight: .medium), color: palette.ink3)
            let rightW = speedLabel.width + 4 + unitLabel.width
            let speedBase = speedLabel.baseline(centeredOn: box.height * 0.45)
            speedLabel.draw(in: context, x: box.width - rightW, baseline: speedBase)
            unitLabel.draw(in: context, x: box.width - unitLabel.width, baseline: speedBase)

            let badgeOrigin = CGPoint(x: 0, y: box.height * 0.28 - 5)
            BoardDrawing.badge(tel.sessionPhase, color: dotColor, idle: palette.ink3, look: .glowDot,
                               glows: palette.glows, at: badgeOrigin, in: context)

            let leftRoom = max(40, box.width - rightW - 22)
            let titleLabel = BoardLabel(titleText, BoardFont(size: size == .small ? 13 : 14.5, weight: .semibold), color: palette.ink)
                .truncated(to: leftRoom)
            titleLabel.draw(in: context, x: 14, baseline: titleLabel.baseline(centeredOn: box.height * 0.30))

            let subLabel = BoardLabel(subText, BoardFont(size: size == .small ? 10.5 : 11.5, weight: .regular), color: palette.ink2)
                .truncated(to: leftRoom)
            subLabel.draw(in: context, x: 14, baseline: subLabel.baseline(centeredOn: box.height * 0.74))

            BoardDrawing.fill(CGRect(x: 0, y: box.height - 1, width: box.width, height: 1), color: palette.line, in: context)
        }
    }

    // MARK: - Section 2: KPI Trio

    private func kpiRowItem(tel: BoardTelemetryTick, frame: CGRect, gap: CGFloat, theme: AnyHashable) -> BoardContentItem {
        let palette = self.palette, l10n = self.l10n, size = self.size
        let ttftMs = tel.sessionTtftMs ?? tel.todayAverageTtftMs
        let ttftText = ttftMs.map(Self.formatLatency) ?? "–"
        let ttftSub: String = if tel.sessionTtftMs != nil, let avg = tel.todayAverageTtftMs {
            l10n("telemetry.ttft.avg", Self.formatLatency(avg))
        } else if tel.todayAverageTtftMs != nil {
            l10n("telemetry.todayAvg")
        } else {
            l10n("telemetry.noSample")
        }

        let cacheText = tel.cacheHitRate.map { "\(Int(($0 * 100).rounded()))%" } ?? "–"
        let cacheSub: String = if let ttl = tel.cacheTtlRemainingSec {
            "TTL \(Self.formatCountdown(ttl))"
        } else if let saved = tel.cacheSavedText {
            l10n("telemetry.cache.savedShort", saved)
        } else {
            l10n("telemetry.today")
        }
        let cacheAccent: RGBColor = if let rate = tel.cacheHitRate {
            rate >= 0.7 ? (palette.dark ? BoardPalette.mint : RGBColor(hex: 0x0F7A55))
                : rate >= 0.35 ? palette.ink
                : RGBColor(hex: 0xF59E0B)
        } else {
            palette.ink2
        }

        let ctxPctText: String
        let ctxSub: String
        let ctxAccent: RGBColor
        if let ctx = tel.context {
            if let frac = ctx.fraction {
                let pct = Int((frac * 100).rounded())
                ctxPctText = "\(pct)%"
                ctxSub = "\(SpeedFormat.tokens(ctx.usedTokens))/\(SpeedFormat.tokens(ctx.maxTokens ?? 0))"
                ctxAccent = frac >= 0.8 ? BoardPalette.red : frac >= 0.6 ? RGBColor(hex: 0xF59E0B) : palette.ink
            } else {
                ctxPctText = SpeedFormat.tokens(ctx.usedTokens)
                ctxSub = l10n("telemetry.context.used")
                ctxAccent = palette.ink
            }
        } else {
            ctxPctText = "–"
            ctxSub = l10n("telemetry.context.idle")
            ctxAccent = palette.ink2
        }

        let rev = AnyHashable([
            AnyHashable(ttftText), AnyHashable(ttftSub), AnyHashable(cacheText), AnyHashable(cacheSub),
            AnyHashable(ctxPctText), AnyHashable(ctxSub), theme,
        ])
        return BoardContentItem(key: "tel.kpi", frame: frame, motion: .none, revision: rev) { context, box in
            let cardW = (box.width - 2 * gap) / 3
            let cards: [(title: String, val: String, sub: String, color: RGBColor)] = [
                (l10n("telemetry.kpi.ttft"), ttftText, ttftSub, palette.ink),
                (l10n("telemetry.kpi.cache"), cacheText, cacheSub, cacheAccent),
                (l10n("telemetry.kpi.context"), ctxPctText, ctxSub, ctxAccent),
            ]
            let labelFont = BoardFont(size: size == .small ? 9.5 : 10, weight: .medium)
            let valFont = BoardFont(size: size == .small ? 14 : size == .medium ? 16 : 18, weight: .bold, tabular: true)
            let subFont = BoardFont(size: size == .small ? 8.5 : 9.5, weight: .regular, tabular: true)
            for (idx, card) in cards.enumerated() {
                let rect = CGRect(x: CGFloat(idx) * (cardW + gap), y: 0, width: cardW, height: box.height)
                BoardDrawing.fill(rect, radius: 9, color: palette.fill, in: context)
                BoardDrawing.stroke(rect, radius: 9, width: 0.75, color: palette.line, in: context)
                let innerW = rect.width - 12
                let t = BoardLabel(card.title, labelFont, color: palette.ink3).truncated(to: innerW)
                t.draw(in: context, x: rect.minX + 6, baseline: t.baseline(centeredOn: rect.height * 0.22))
                let v = BoardLabel(card.val, valFont, color: card.color).truncated(to: innerW)
                v.draw(in: context, x: rect.minX + 6, baseline: v.baseline(centeredOn: rect.height * 0.56))
                let s = BoardLabel(card.sub, subFont, color: palette.ink2).truncated(to: innerW)
                s.draw(in: context, x: rect.minX + 6, baseline: s.baseline(centeredOn: rect.height * 0.84))
            }
        }
    }

    // MARK: - Section 3: Context Window 10-Bucket Composition

    private func contextCardItem(tel: BoardTelemetryTick, frame: CGRect, theme: AnyHashable) -> BoardContentItem {
        let palette = self.palette, l10n = self.l10n, size = self.size
        let ctx = tel.context
        let entries = ctx?.breakdown?.sortedEntries ?? []
        let rev = AnyHashable([
            AnyHashable(ctx), AnyHashable(tel.cacheSavedText ?? ""), AnyHashable(frame.height.rounded()), theme,
        ])
        return BoardContentItem(key: "tel.context", frame: frame, motion: .none, revision: rev) { context, box in
            let cardRect = CGRect(origin: .zero, size: box)
            BoardDrawing.fill(cardRect, radius: 10, color: palette.fill, in: context)
            BoardDrawing.stroke(cardRect, radius: 10, width: 0.75, color: palette.line, in: context)

            let insetX: CGFloat = size == .small ? 8 : 10
            let innerW = box.width - 2 * insetX
            let titleFont = BoardFont(size: size == .small ? 10 : 11, weight: .semibold)
            let rightFont = BoardFont(size: size == .small ? 9.5 : 10.5, weight: .medium, tabular: true)

            let headerY: CGFloat = size == .small ? 13 : 15
            let headerTitle = BoardLabel(l10n("telemetry.breakdown.title"), titleFont, color: palette.ink2)
            headerTitle.draw(in: context, x: insetX, baseline: headerTitle.baseline(centeredOn: headerY))

            let rightText: String = if let ctx {
                if let maxT = ctx.maxTokens, maxT > 0 {
                    "\(SpeedFormat.tokens(ctx.usedTokens)) / \(SpeedFormat.tokens(maxT))"
                } else {
                    SpeedFormat.tokens(ctx.usedTokens)
                }
            } else {
                l10n("telemetry.breakdown.empty")
            }
            let rightLabel = BoardLabel(rightText, rightFont, color: palette.ink3).truncated(to: innerW * 0.55)
            rightLabel.draw(in: context, x: box.width - insetX - rightLabel.width, baseline: rightLabel.baseline(centeredOn: headerY))

            // Stacked horizontal bar
            let barY = headerY + (size == .small ? 11 : 13)
            let barH: CGFloat = size == .small ? 7 : 8.5
            let barRect = CGRect(x: insetX, y: barY, width: innerW, height: barH)
            BoardDrawing.fill(barRect, radius: barH / 2, color: palette.unlit, in: context)

            if let ctx {
                let fillFraction = ctx.fraction ?? (ctx.usedTokens > 0 ? 1.0 : 0.0)
                let filledW = innerW * CGFloat(min(1, max(0, fillFraction)))
                if !entries.isEmpty {
                    let breakdownTotal = max(1, entries.reduce(0) { $0 + $1.tokens })
                    context.saveGState()
                    context.addPath(CGPath(roundedRect: barRect, cornerWidth: barH / 2, cornerHeight: barH / 2, transform: nil))
                    context.clip()
                    var cursorX = barRect.minX
                    let usableW = max(barH, filledW)
                    for entry in entries {
                        let segW = usableW * CGFloat(entry.tokens) / CGFloat(breakdownTotal)
                        if segW < 1 { continue }
                        let segRect = CGRect(x: cursorX, y: barRect.minY, width: max(1.5, segW - 0.75), height: barH)
                        BoardDrawing.fill(segRect, color: Self.bucketColor(entry.bucket, dark: palette.dark), in: context)
                        cursorX += segW
                    }
                    context.restoreGState()
                } else if filledW > 0 {
                    let singleColor: RGBColor = (ctx.fraction ?? 0) >= 0.8 ? BoardPalette.red
                        : (ctx.fraction ?? 0) >= 0.6 ? RGBColor(hex: 0xF59E0B) : palette.source(.antigravity)
                    BoardDrawing.fill(CGRect(x: barRect.minX, y: barRect.minY, width: max(barH, filledW), height: barH),
                                      radius: barH / 2, color: singleColor, in: context)
                }
            }

            // Two-column legend for top buckets
            let legendTop = barRect.maxY + (size == .small ? 7 : 9)
            let availH = max(0, box.height - legendTop - 6)
            let rowH: CGFloat = size == .small ? 14 : size == .medium ? 16 : 18
            let maxRows = max(1, min(4, Int(availH / rowH)))
            let maxItems = maxRows * 2
            let legendFont = BoardFont(size: size == .small ? 9.5 : size == .medium ? 10.5 : 11, weight: .regular)
            let valFont = BoardFont(size: size == .small ? 9.5 : size == .medium ? 10.5 : 11, weight: .medium, tabular: true)

            if entries.isEmpty {
                let note = ctx == nil ? l10n("telemetry.breakdown.waiting") : l10n("telemetry.breakdown.unavailable")
                let noteLabel = BoardLabel(note, legendFont, color: palette.ink3).truncated(to: innerW)
                noteLabel.draw(in: context, x: insetX, baseline: noteLabel.baseline(centeredOn: legendTop + availH * 0.45))
            } else {
                let breakdownTotal = max(1, entries.reduce(0) { $0 + $1.tokens })
                let colGap: CGFloat = 10
                let colW = (innerW - colGap) / 2
                for (index, entry) in entries.prefix(maxItems).enumerated() {
                    let col = index % 2
                    let row = index / 2
                    let x0 = insetX + CGFloat(col) * (colW + colGap)
                    let midY = legendTop + CGFloat(row) * rowH + rowH * 0.5
                    let color = Self.bucketColor(entry.bucket, dark: palette.dark)
                    BoardDrawing.fillCircle(CGRect(x: x0, y: midY - 3, width: 6, height: 6), color: color, in: context)
                    let pct = Int((Double(entry.tokens) * 100 / Double(breakdownTotal)).rounded())
                    let metricText = "\(SpeedFormat.tokens(entry.tokens)) (\(pct)%)"
                    let metricLabel = BoardLabel(metricText, valFont, color: palette.ink2)
                    metricLabel.draw(in: context, x: x0 + colW - metricLabel.width, baseline: metricLabel.baseline(centeredOn: midY))
                    let nameRoom = max(20, colW - 10 - metricLabel.width - 4)
                    let nameLabel = BoardLabel(l10n("telemetry.bucket.\(entry.bucket.rawValue)"), legendFont, color: palette.ink)
                        .truncated(to: nameRoom)
                    nameLabel.draw(in: context, x: x0 + 9, baseline: nameLabel.baseline(centeredOn: midY))
                }
            }
        }
    }

    // MARK: - Section 4: Compact Quota Bars

    private func quotaItem(quotas: [BoardQuotaMiniLine], frame: CGRect, theme: AnyHashable) -> BoardContentItem {
        let palette = self.palette, size = self.size
        let rev = AnyHashable([AnyHashable(quotas), theme])
        return BoardContentItem(key: "tel.quotas", frame: frame, motion: .none, revision: rev) { context, box in
            let rowH = box.height / CGFloat(max(1, quotas.count))
            let labelFont = BoardFont(size: size == .small ? 9.5 : 10.5, weight: .medium)
            let numFont = BoardFont(size: size == .small ? 9.5 : 10.5, weight: .semibold, tabular: true)
            let resetFont = BoardFont(size: size == .small ? 9 : 10, weight: .regular, tabular: true)
            for (idx, q) in quotas.enumerated() {
                let midY = CGFloat(idx) * rowH + rowH * 0.5
                let labelW: CGFloat = size == .small ? 78 : size == .medium ? 96 : 114
                let label = BoardLabel(q.label, labelFont, color: palette.ink2).truncated(to: labelW)
                label.draw(in: context, x: 0, baseline: label.baseline(centeredOn: midY))

                let resetLabel = q.resetText.map { BoardLabel($0, resetFont, color: palette.ink3) }
                let resetW: CGFloat = resetLabel.map { $0.width + 6 } ?? 0
                let pctColor: RGBColor = q.level == .critical ? BoardPalette.red
                    : q.level == .warning ? RGBColor(hex: 0xF59E0B) : palette.ink
                let pctLabel = BoardLabel(q.percentText, numFont, color: pctColor)
                pctLabel.draw(in: context, x: box.width - resetW - pctLabel.width, baseline: pctLabel.baseline(centeredOn: midY))
                if let resetLabel {
                    resetLabel.draw(in: context, x: box.width - resetLabel.width, baseline: resetLabel.baseline(centeredOn: midY))
                }

                let barX = labelW + 6
                let barEnd = box.width - resetW - pctLabel.width - 8
                let barW = max(24, barEnd - barX)
                let barRect = CGRect(x: barX, y: midY - 2.5, width: barW, height: 5)
                BoardDrawing.fill(barRect, radius: 2.5, color: palette.unlit, in: context)
                let fillW = barW * CGFloat(min(1, max(0, q.fraction)))
                if fillW > 0 {
                    let fillColor: RGBColor = q.level == .critical ? BoardPalette.red
                        : q.level == .warning ? RGBColor(hex: 0xF59E0B) : BoardPalette.mint
                    BoardDrawing.fill(CGRect(x: barX, y: midY - 2.5, width: max(4, fillW), height: 5),
                                      radius: 2.5, color: fillColor, in: context)
                }
            }
        }
    }

    // MARK: - Section 5: Footer

    private func footerItem(tick: BoardTick, frame: CGRect, theme: AnyHashable) -> BoardContentItem {
        let palette = self.palette, l10n = self.l10n, size = self.size
        let cost = tick.costText ?? ""
        let rev = AnyHashable([AnyHashable(tick.todayText), AnyHashable(cost), AnyHashable(tick.peakText), theme])
        return BoardContentItem(key: "tel.footer", frame: frame, motion: .none, revision: rev) { context, box in
            BoardDrawing.fill(CGRect(x: 0, y: 0, width: box.width, height: 1), color: palette.line, in: context)
            let font = BoardFont(size: size == .small ? 9.5 : 10.5, weight: .medium, tabular: true)
            let midY = box.height * 0.58
            var leftParts = ["\(l10n("boards.today")) \(tick.todayText)"]
            if !cost.isEmpty { leftParts.append(cost) }
            let left = BoardLabel(leftParts.joined(separator: " · "), font, color: palette.ink2)
            let right = BoardLabel("\(l10n("boards.peak")) \(tick.peakText)", font, color: palette.ink3)
            left.truncated(to: max(40, box.width - right.width - 8)).draw(in: context, x: 0, baseline: left.baseline(centeredOn: midY))
            right.draw(in: context, x: box.width - right.width, baseline: right.baseline(centeredOn: midY))
        }
    }

    // MARK: - Helpers

    static func formatLatency(_ ms: Int64) -> String {
        if ms < 1000 { return "\(ms)ms" }
        let sec = Double(ms) / 1000.0
        return sec < 10 ? String(format: "%.1fs", sec) : String(format: "%.0fs", sec)
    }

    static func formatCountdown(_ sec: Int) -> String {
        let m = sec / 60
        let s = sec % 60
        return String(format: "%d:%02d", m, s)
    }

    static func bucketColor(_ bucket: ContextBreakdown.Bucket, dark: Bool) -> RGBColor {
        switch bucket {
        case .toolResults: dark ? RGBColor(hex: 0x38BDF8) : RGBColor(hex: 0x0284C7)
        case .mcpTools: dark ? RGBColor(hex: 0xA78BFA) : RGBColor(hex: 0x7C3AED)
        case .systemPrompt: dark ? RGBColor(hex: 0x60A5FA) : RGBColor(hex: 0x2563EB)
        case .systemTools: dark ? RGBColor(hex: 0x818CF8) : RGBColor(hex: 0x4F46E5)
        case .userMessages: dark ? RGBColor(hex: 0x34D399) : RGBColor(hex: 0x059669)
        case .assistantReplies: dark ? RGBColor(hex: 0xFBBF24) : RGBColor(hex: 0xD97706)
        case .skills: dark ? RGBColor(hex: 0xF472B6) : RGBColor(hex: 0xDB2777)
        case .userRules: dark ? RGBColor(hex: 0xFB923C) : RGBColor(hex: 0xEA580C)
        case .subagentNotices: dark ? RGBColor(hex: 0x2DD4BF) : RGBColor(hex: 0x0D9488)
        case .compactionSummary: dark ? RGBColor(hex: 0x94A3B8) : RGBColor(hex: 0x64748B)
        }
    }
}
