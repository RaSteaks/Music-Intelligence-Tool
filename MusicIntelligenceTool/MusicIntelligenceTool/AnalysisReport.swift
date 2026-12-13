import AppKit
import CoreText

@MainActor
enum AnalysisReport {
    static func pdf(song: SongRecord, rows: [Mark], confirmedOnly: Bool) throws -> Data {
        let data = NSMutableData()
        var paper = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &paper, nil) else {
            throw StudioError.message("无法创建 PDF 文档。")
        }
        let edition = confirmedOnly ? "人工校对稿" : "音乐分析报告"
        let pages = ReportPages(context: context, paper: paper, edition: "\(edition)    /    第 \(song.revision) 版")
        pages.newPage()
        pages.text(URL(fileURLWithPath: song.path).lastPathComponent, size: 22, weight: .semibold)
        pages.text("\(edition)    ·    \(clockText(song.duration))    ·    第 \(song.revision) 版    ·    原曲时间", muted: true)
        let ordered = rows.sorted { ($0.start, $0.end, $0.id) < ($1.start, $1.end, $1.id) }
        let sections = ordered.filter { $0.kind == "section" }
        if !sections.isEmpty, song.duration > 0 {
            pages.timeline(sections, duration: song.duration)
        }

        // The reviewed edition has no path to derived metrics, model descriptions,
        // cross-passage findings or the unfiltered record's other marks.
        if !confirmedOnly {
            pages.text("名称与时间分别标注来源。自动测量、和声解释与唱法线索均需结合原曲试听。", muted: true)
            pages.measurements(song)
            let melody = song.melodyStudySummary(in: 0...song.duration)
            if !melody.isEmpty {
                pages.heading("旋律与演唱")
                for line in melody { pages.text(line) }
                pages.text("依据为检测音高、音符和可用拍点。核心音区仅描述本录音中的主导旋律。", muted: true)
            }
        }

        let groups = [("section", "段落"), ("chord", "和弦与功能"), ("lyric", "歌词"),
                      ("note", "注释"), ("event", "声部与事件"), ("melody_note", "旋律音符")]
        let byKind = Dictionary(grouping: ordered, by: \.kind)
        for (kind, title) in groups {
            guard let entries = byKind[kind], !entries.isEmpty else { continue }
            pages.heading("\(title)    ·    \(entries.count)")
            let readings: [HarmonyReading] = !confirmedOnly && kind == "chord" ? song.harmonyAnalysis ?? [] : []
            let byChord = Dictionary(grouping: readings, by: \.chordID)
            for row in entries {
                let label = row.fields["label"]
                let body = row.fields["content"]
                let name = confirmedOnly ? label?.confirmed : label?.value
                let content = confirmedOnly ? body?.confirmed : body?.value
                let role = kind == "note" ? row.fields["part_role"]?.confirmed : nil
                var parts = [name, content].compactMap { $0 }.filter { !$0.isEmpty }
                if let role, !role.isEmpty { parts.append("人工声部标注 · " + role) }
                let text = parts.joined(separator: "    ")
                guard !text.isEmpty else { continue }
                pages.entry(time: timeRangeText(row.timeRange), text: text)
                if confirmedOnly { continue }

                var sources = [String]()
                if name?.isEmpty == false { sources.append(label?.confirmed == nil ? "名称待核对" : "名称已确认") }
                if content?.isEmpty == false { sources.append(body?.confirmed == nil ? "正文待核对" : "正文已确认") }
                if row.startConfirmed && row.endConfirmed {
                    sources.append("时间已确认")
                } else {
                    sources.append("时间待核对")
                }
                sources.append(row.source)
                pages.text(sources.joined(separator: " · "), size: 8.5, muted: true, indent: 118)
                if kind == "section", let metrics = song.sectionAnalyses?[row.id]?.metrics {
                    let detail = ReportPages.acousticMeasures(metrics)
                    if !detail.isEmpty { pages.text(detail, size: 9, indent: 118) }
                }
                for reading in byChord[row.id] ?? [] where reading.label == name && !reading.summary.isEmpty {
                    pages.text("和声候选 · " + reading.summary, size: 9, indent: 118)
                }
            }
        }
        if !confirmedOnly {
            let pairs = song.versionComparisons?.first { $0.trackID == song.trackID }?.passages ?? []
            let differences = pairs.filter { !$0.stale }.flatMap { $0.differences ?? [] }
            if !differences.isEmpty {
                pages.heading("同曲对照    ·    待试听的差异")
                for finding in differences {
                    let a = timeRangeText(finding.a.start...finding.a.end)
                    let b = timeRangeText(finding.b.start...finding.b.end)
                    pages.text(finding.text, weight: .medium)
                    pages.text("A    \(a)       /       B    \(b)", size: 9, muted: true)
                }
            }
        }
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }
}

@MainActor
private final class ReportPages {
    private let context: CGContext
    private let paper: CGRect
    private let edition: String
    private let ink = CGColor(red: 0.09, green: 0.14, blue: 0.18, alpha: 1)
    private let mutedInk = CGColor(red: 0.31, green: 0.37, blue: 0.40, alpha: 1)
    private let teal = CGColor(red: 0.05, green: 0.39, blue: 0.36, alpha: 1)
    private let rule = CGColor(gray: 0.90, alpha: 1)
    private let margin: CGFloat = 40
    private var width: CGFloat { paper.width - 2 * margin }
    private var page = 0
    private var y: CGFloat = 0

    init(context: CGContext, paper: CGRect, edition: String) {
        self.context = context
        self.paper = paper
        self.edition = edition
    }

    func newPage() {
        if page > 0 { context.endPDFPage() }
        context.beginPDFPage(nil)
        page += 1
        context.textMatrix = .identity
        stamp("MUSIC INTELLIGENCE TOOL", x: margin, baseline: 30, color: teal)
        stamp(edition, x: paper.width - margin, baseline: 30, color: mutedInk, right: true)
        bar(x: margin, top: 39, width: width, height: 0.6, color: rule)
        bar(x: margin, top: paper.height - 40, width: width, height: 0.6, color: rule)
        stamp("时间按原曲记录    /    分钟、秒", x: margin, baseline: paper.height - 22, color: mutedInk)
        stamp("第 \(page) 页", x: paper.width - margin, baseline: paper.height - 22, color: mutedInk, right: true)
        y = 55
    }

    private func reserve(_ height: CGFloat) {
        if y + height > paper.height - 52 { newPage() }
    }

    private func bar(x: CGFloat, top: CGFloat, width: CGFloat, height: CGFloat, color: CGColor) {
        context.setFillColor(color)
        context.fill(CGRect(x: x, y: paper.height - top - height, width: width, height: height))
    }

    private func styled(_ value: String, size: CGFloat, weight: NSFont.Weight, color: CGColor) -> NSAttributedString {
        NSAttributedString(string: value, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ])
    }

    private func stamp(_ value: String, x: CGFloat, baseline: CGFloat, color: CGColor, right: Bool = false) {
        let line = CTLineCreateWithAttributedString(styled(value, size: 8.5, weight: .medium, color: color) as CFAttributedString)
        let advance = right ? CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) : 0
        context.textPosition = CGPoint(x: x - advance, y: paper.height - baseline)
        CTLineDraw(line, context)
    }

    // Typeset in UTF-16 offsets through Core Text. Long Chinese lyrics and handwritten
    // notes can continue across pages without splitting a composed character.
    func text(_ value: String, size: CGFloat = 10, weight: NSFont.Weight = .regular,
              muted: Bool = false, indent: CGFloat = 0) {
        let string = styled(value, size: size, weight: weight, color: muted ? mutedInk : ink)
        let typesetter = CTTypesetterCreateWithAttributedString(string as CFAttributedString)
        var offset = 0
        while offset < string.length {
            let count = CTTypesetterSuggestLineBreak(typesetter, offset, Double(width - indent))
            let length = count > 0 ? count : (string.string as NSString).rangeOfComposedCharacterSequence(at: offset).length
            let line = CTTypesetterCreateLine(typesetter, CFRange(location: offset, length: length))
            var ascent: CGFloat = 0, descent: CGFloat = 0
            _ = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            let height = max(size * 1.45, ascent + descent + 2)
            reserve(height)
            context.textPosition = CGPoint(x: margin + indent, y: paper.height - y - ascent)
            CTLineDraw(line, context)
            y += height
            offset += length
        }
        y += 3
    }

    func heading(_ name: String) {
        reserve(76)
        y += 12
        bar(x: margin, top: y + 1, width: 3, height: 15, color: teal)
        text(name, size: 13, weight: .semibold, indent: 10)
        y += 3
    }

    func entry(time: String, text value: String) {
        reserve(42)
        bar(x: margin, top: y, width: width, height: 0.45, color: rule)
        y += 5
        stamp(time, x: margin, baseline: y + 9, color: teal)
        text(value, weight: .medium, indent: 118)
    }

    func timeline(_ sections: [Mark], duration: Double) {
        reserve(52)
        y += 8
        bar(x: margin, top: y, width: width, height: 13, color: rule)
        for (i, row) in sections.enumerated() {
            let x = margin + width * row.start / duration
            let span = width * (row.end - row.start) / duration
            bar(x: x, top: y, width: max(0, span - 0.6), height: 13, color: i.isMultiple(of: 2) ? teal : ink)
        }
        stamp("00:00", x: margin, baseline: y + 26, color: mutedInk)
        stamp("段落分布    ·    灰色为未收录区间", x: margin + 56, baseline: y + 26, color: mutedInk)
        stamp(clockText(duration), x: margin + width, baseline: y + 26, color: mutedInk, right: true)
        y += 35
    }

    static func acousticMeasures(_ metrics: [String: Double]) -> String {
        let measures = [("short_lufs", "短时响度均值 %.1f LUFS", 1.0),
                        ("onsets_per_s", "起音 %.1f 次/秒", 1.0), ("side_share", "侧向能量 %.1f%%", 100.0)]
        return measures.compactMap { key, format, scale -> String? in
            guard let value = metrics["mean_" + key], let coverage = metrics["coverage_" + key] else { return nil }
            return String(format: format, value * scale) + String(format: "（覆盖 %.0f%%）", coverage * 100)
        }.joined(separator: "    ")
    }

    func measurements(_ song: SongRecord) {
        let metrics = song.sectionMetrics(in: [AnalysisRange(start: 0, end: song.duration)], includingArrangement: true)
        let acoustics = Self.acousticMeasures(metrics)
        let tracks = CloudAudioSource.allCases.filter { metrics[$0.rawValue + "_activity_fraction"] != nil }
        guard !acoustics.isEmpty || !tracks.isEmpty else { return }
        reserve(98 + 18 * CGFloat(tracks.count))
        heading("声学与分轨")
        if !acoustics.isEmpty { text(acoustics) }
        guard !tracks.isEmpty else { return }
        text("条形长度表示已测时段内的分轨能量活动占比。覆盖率按全曲时长计算，缺测音轨不列入。", muted: true)
        for track in tracks {
            guard let activity = metrics[track.rawValue + "_activity_fraction"],
                  let coverage = metrics[track.rawValue + "_coverage"] else { continue }
            reserve(18)
            stamp(track.title, x: margin, baseline: y + 10, color: ink)
            let length = width - 202
            bar(x: margin + 62, top: y + 4, width: length, height: 6, color: rule)
            bar(x: margin + 62, top: y + 4, width: length * activity, height: 6, color: teal)
            let value = String(format: "活动 %.1f%%    /    覆盖 %.1f%%", activity * 100, coverage * 100)
            stamp(value, x: margin + width, baseline: y + 10, color: ink, right: true)
            y += 18
        }
    }
}
