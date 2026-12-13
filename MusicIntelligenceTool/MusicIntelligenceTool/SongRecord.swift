import Foundation
import CryptoKit

struct ReviewedText: Codable, Equatable {
    var suggested: String?
    var confirmed: String?
    var hint: String?
    var origin: SuggestionOrigin?
    var rejected: Bool?
    var suggestionAvailable: Bool { rejected != true && origin?.stale != true }
    var value: String? { confirmed ?? (suggestionAvailable ? suggested : nil) }
}

struct Mark: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var kind: String
    var start: Double
    var end: Double
    var source: String
    var startConfirmed = false
    var endConfirmed = false
    var fields: [String: ReviewedText] = [:]
    var metrics: [String: Double] = [:]
    var analysisStale: Bool?
    var relatedIDs: [String]?
    var modelTags: [String]?
    var inputSignature: String?
    var relation: ListeningRelation?
    var effectiveRelation: ListeningRelation? {
        guard analysisStale != true, fields["content"]?.suggestionAvailable == true,
              relation?.ranges.first == AnalysisRange(start: start, end: end) else { return nil }
        return relation
    }

    /// Confirming the observation preserves its text, not stale model timing.
    var effectiveListeningRanges: [AnalysisRange] {
        if analysisStale == true || fields["content"]?.origin?.stale == true {
            return startConfirmed && endConfirmed ? [AnalysisRange(start: start, end: end)] : []
        }
        return effectiveRelation?.ranges ?? [AnalysisRange(start: start, end: end)]
    }

    var label: String {
        if let confirmed = fields["label"]?.confirmed { return confirmed }
        if analysisStale == true { return "待更新的分析" }
        if let value = fields["label"]?.value { return value }
        if let field = fields["label"], field.suggested == nil { return "" }
        if kind == "insight" { return fields["label"]?.origin?.stale == true ? "待更新的解读" : "已拒绝的解读" }
        return kind
    }
    /// Analysis merging protects any human input, including boundaries and hints.
    var reviewed: Bool {
        startConfirmed || endConfirmed || fields.values.contains { $0.confirmed != nil || $0.hint != nil || $0.rejected == true }
    }
    var reviewStatus: ReviewStatus {
        let content = fields["content"]
        let field = kind == "insight" && (content?.confirmed != nil || content?.suggested != nil) ? content : fields["label"]
        let hasText = field?.confirmed?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if hasText || hasConfirmedNoteContent || (kind == "lyric" && excludesSungText) {
            return .confirmed
        }
        if analysisStale == true || field?.origin?.stale == true { return .stale }
        if field?.rejected == true { return .rejected }
        if ["lyric", "note", "section"].contains(kind), field?.value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            return .unfilled
        }
        return reviewed ? .edited : .pending
    }

    var timeRange: ClosedRange<Double> { start...end }

    func overlaps(_ range: Range<Double>) -> Bool {
        start == end ? range.contains(start) : start < range.upperBound && end > range.lowerBound
    }

    fileprivate func measuredIn(_ range: Range<Double>) -> Bool {
        guard kind == "groove_hit" else { return overlaps(range) }
        // A pair owns two instantaneous attacks, including the one at its displayed end.
        return metrics["drum_s"].map(range.contains) == true || metrics["bass_s"].map(range.contains) == true
    }

    fileprivate func grooveRemainder(outside range: Range<Double>) -> Mark? {
        guard kind == "groove_hit", let drum = metrics["drum_s"], let bass = metrics["bass_s"],
              range.contains(drum) != range.contains(bass) else { return nil }
        let keepDrum = !range.contains(drum)
        let time = keepDrum ? drum : bass
        // Beat metrics describe the earlier attack. They cannot be transferred to the later one.
        var kept = time == start ? metrics : [:]
        kept.removeValue(forKey: keepDrum ? "bass_s" : "drum_s")
        kept[keepDrum ? "drum_s" : "bass_s"] = time
        return Mark(id: reviewed ? UUID().uuidString : id, kind: kind, start: time, end: time, source: source,
                    fields: ["label": ReviewedText(suggested: keepDrum ? "鼓轨起音" : "贝斯轨起音")],
                    metrics: kept, analysisStale: analysisStale)
    }
    static func manual(_ kind: String, from: Double, to: Double, label: String) -> Mark {
        // An empty label is an unfilled slot, not a confirmed clear.
        Mark(kind: kind, start: from, end: to, source: "user", startConfirmed: true, endConfirmed: true,
             fields: ["label": label.isEmpty ? ReviewedText() : ReviewedText(confirmed: label)])
    }
}

enum ReviewStatus {
    case unfilled, pending, edited, confirmed, rejected, stale

    var needsReview: Bool { self != .confirmed && self != .rejected }

    var title: String {
        switch self {
        case .unfilled: "待填写"
        case .pending: "待核对"
        case .edited: "已修改，待核对"
        case .confirmed: "已确认"
        case .rejected: "已拒绝"
        case .stale: "待更新"
        }
    }
}

extension Mark {
    // This subset of Music2Emo's mood/theme vocabulary describes a listening
    // impression. Usage, seasonal and genre tags remain in the raw model output.
    private static let moodNames = [
        "calm": "平静", "cool": "冷峻", "dark": "暗沉", "deep": "深沉", "dramatic": "戏剧感",
        "dream": "梦幻", "emotional": "感性", "energetic": "充满活力", "epic": "恢宏",
        "fun": "轻快有趣", "funny": "诙谐", "groovy": "律动感", "happy": "欢快", "heavy": "厚重",
        "hopeful": "充满希望", "inspiring": "振奋", "love": "爱意", "meditative": "沉静",
        "melancholic": "惆怅", "motivational": "激昂", "positive": "积极", "powerful": "有力量",
        "relaxing": "放松", "romantic": "浪漫", "sad": "忧伤", "sexy": "性感", "soft": "柔和",
        "upbeat": "轻快", "uplifting": "昂扬"
    ]

    mutating func describeMusic2EmoWindow() {
        guard kind == "emotion", source == "Music2Emo" else { return }
        let raw = fields["label"]?.suggested ?? ""
        let tags = raw.components(separatedBy: "、").filter { !$0.isEmpty }
        let rawLabel = tags.allSatisfy { $0.allSatisfy(\.isASCII) }
        if modelTags == nil {
            // Earlier releases stored English tokens in the label or in a
            // generated content line. User-confirmed prose is never parsed.
            let prefix = "模型原始标签（含主题与用途）："
            if rawLabel, !raw.isEmpty { modelTags = tags }
            else if let line = fields["content"]?.suggested?.components(separatedBy: "\n").first(where: { $0.hasPrefix(prefix) }) {
                modelTags = String(line.dropFirst(prefix.count)).components(separatedBy: "、").filter { !$0.isEmpty }
            }
        }
        guard rawLabel, analysisStale != true, fields["label"]?.rejected != true,
              let valence = metrics["valence"], let arousal = metrics["arousal"] else { return }

        let tone = valence < 4 ? "偏低沉" : valence > 6 ? "偏明朗" : "情绪色彩居中"
        let energy = arousal < 4 ? "较舒缓" : arousal > 6 ? "较激动" : "激动程度适中"
        let moods = tags.compactMap { Self.moodNames[$0] }
        fields["label", default: ReviewedText()].suggested = moods.isEmpty
            ? "\(tone) · \(energy)" : moods.prefix(3).joined(separator: "、")
        if fields["mood"]?.suggested == nil {
            fields["mood", default: ReviewedText()].suggested = String(
                format: "%@（效价 %.1f/9），%@（唤醒度 %.1f/9）", tone, valence, energy, arousal)
        }
        if fields["content"]?.suggested == nil {
            var detail: [String] = []
            if !moods.isEmpty { detail.append("听感候选：" + moods.joined(separator: "、")) }
            if !raw.isEmpty { detail.append("模型原始标签（含主题与用途）：" + raw) }
            if !detail.isEmpty { fields["content", default: ReviewedText()].suggested = detail.joined(separator: "\n") }
        }
    }
}

enum AnalysisJob: String, CaseIterable, Identifiable {
    case structure, acoustics, rhythm, harmony, repetition, melody, lyrics, emotion, events, alignment, groove
    var id: Self { self }
    var requiresWholeTrack: Bool { self == .structure || self == .repetition }
    var title: String {
        switch self {
        case .structure: "结构 · 节拍 · 分轨"
        case .acoustics: "声学特征"
        case .harmony: "调性与和弦"
        case .rhythm: "节奏与律动"
        case .repetition: "重复结构与段落关系（全曲）"
        case .melody: "主导旋律与音域"
        case .lyrics: "逐句歌词"
        case .emotion: "情绪标签与走势"
        case .groove: "鼓与贝斯的拍位配合"
        case .events: "声部活动与停顿"
        case .alignment: "歌词字词对齐"
        }
    }
    var kinds: Set<String> {
        switch self {
        case .structure: ["section", "beat", "downbeat"]
        case .acoustics: ["acoustic", "onset", "loudness"]
        case .harmony: ["chord", "key", "key_region", "modulation"]
        case .rhythm: ["rhythm_beat", "tempo", "rhythm_summary"]
        case .repetition: ["repetition"]
        case .melody: ["pitch", "melody_note", "melody_summary", "melody_phrase", "melody_motif"]
        case .lyrics: ["lyric", "word"]
        case .emotion: ["emotion"]
        case .events: ["event"]
        case .groove: ["groove_hit", "groove_summary"]
        case .alignment: ["word"]
        }
    }
}

struct JobResult: Codable {
    var marks: [Mark]
    var bpm: Double?
    var key: String?
    var stems: [String: String]?
    var warnings: [String]?
    var coverage: [AnalysisCoverage]?
}

struct AnalysisCoverage: Codable, Equatable {
    var source: String
    var start: Double
    var end: Double
}

extension AnalysisCoverage {
    func excluding(_ range: Range<Double>) -> [Self] {
        if end <= range.lowerBound || start >= range.upperBound { return [self] }
        var parts: [Self] = []
        if start < range.lowerBound { parts.append(Self(source: source, start: start, end: range.lowerBound)) }
        if end > range.upperBound { parts.append(Self(source: source, start: range.upperBound, end: end)) }
        return parts
    }
}

struct SectionAnalysis: Codable, Equatable {
    var summary: String
    var metrics: [String: Double]
    var emotionWindowIDs: [String]
    var insightIDs: [String]
}

struct SongRecord: Codable {
    static let currentSchemaVersion = 7
    var schemaVersion = currentSchemaVersion
    var revision = 0
    var trackID: String
    var path: String
    var duration: Double
    var marks: [Mark] = []
    var status: [String: String] = [:]
    var bpm: Double?
    /// Missing on older recordings. Lock the complete grid, including deliberate gaps.
    var beatGridLocked: Bool?
    var key: String?
    var stems: [String: String] = [:]
    var cloudRuns: [CloudRun]?
    var cloudBatches: [CloudBatch]?
    var warnings: [String: [String]]?
    var coverage: [String: [AnalysisCoverage]]?
    var completedRanges: [String: AnalysisRange]?
    var sectionAnalyses: [String: SectionAnalysis]?
    var harmonyAnalysis: [HarmonyReading]?
    var versionComparisons: [VersionComparison]?
    var wholeSongAnalyses: [String: WholeSongAnalysis]?

    var sections: [Mark] { marks.filter { $0.kind == "section" }.sorted { $0.start < $1.start } }

    func hasCompleted(_ job: AnalysisJob, in range: ClosedRange<Double>) -> Bool {
        guard ["完成", "无可靠结果"].contains(status[job.rawValue]) else { return false }
        if let completed = completedRanges?[job.rawValue] {
            return completed.start <= range.lowerBound && completed.end >= range.upperBound
        }
        // Older records only prove coverage for modules that always ran on the whole track.
        return job.requiresWholeTrack
    }

    init(url: URL, duration: Double) {
        path = url.standardizedFileURL.resolvingSymlinksInPath().path
        trackID = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        self.duration = duration
        marks = [Mark(kind: "section", start: 0, end: duration, source: "initial",
                      fields: ["label": ReviewedText(suggested: "全曲")])]
    }

    mutating func split(_ id: String, at time: Double) {
        guard let i = marks.firstIndex(where: { $0.id == id }), time > marks[i].start, time < marks[i].end else { return }
        var right = marks[i]
        right.id = UUID().uuidString
        right.start = time
        right.startConfirmed = true
        marks[i].end = time
        marks[i].endConfirmed = true
        marks.append(right)
        if right.kind == "lyric" {
            // The original text cannot describe both halves after a manual split; the new half starts unfilled.
            marks[marks.count - 1].fields["label"] = ReviewedText()
            invalidateWords(from: marks[i].start, to: right.end)
        }
    }

    mutating func moveBoundary(left id: String, to time: Double) {
        let ordered = sections
        guard let n = ordered.firstIndex(where: { $0.id == id }), n + 1 < ordered.count,
              time > ordered[n].start, time < ordered[n + 1].end,
              let left = marks.firstIndex(where: { $0.id == id }),
              let right = marks.firstIndex(where: { $0.id == ordered[n + 1].id }) else { return }
        marks[left].end = time
        marks[left].endConfirmed = true
        marks[right].start = time
        marks[right].startConfirmed = true
    }

    mutating func mergeNext(_ id: String) {
        guard let i = marks.firstIndex(where: { $0.id == id }) else { return }
        let row = marks[i]
        guard let next = marks.filter({ $0.kind == row.kind && $0.start >= row.end && $0.id != id })
            .min(by: { $0.start < $1.start }) else { return }
        marks[i].end = next.end
        marks[i].endConfirmed = true
        if row.kind == "lyric" {
            marks[i].fields["label"] = ReviewedText(confirmed: [row.label, next.label].joined(separator: " "))
            invalidateWords(from: row.start, to: next.end)
        }
        marks.removeAll { $0.id == next.id }
    }

    /// Keep the neighbour's identity and annotations while absorbing the deleted interval.
    mutating func deleteSection(_ id: String) -> String? {
        let ordered = sections
        guard ordered.count > 1, let index = ordered.firstIndex(where: { $0.id == id }) else { return nil }
        let neighbour = ordered[index == 0 ? 1 : index - 1]
        guard let i = marks.firstIndex(where: { $0.id == neighbour.id }) else { return nil }
        if index == 0 {
            marks[i].start = ordered[index].start
            marks[i].startConfirmed = true
        } else {
            marks[i].end = ordered[index].end
            marks[i].endConfirmed = true
        }
        marks.removeAll { $0.id == id }
        return neighbour.id
    }

    mutating func invalidateWords(from start: Double, to end: Double) {
        let assigned = Set(marks.lazy.filter { $0.kind == "melody_note" }.compactMap { $0.fields["word_owner"]?.confirmed })
        let lines = marks.filter { $0.kind == "lyric" }
        let liveLines = Set(lines.map(\.id))
        marks = marks.compactMap { word in
            guard word.kind == "word", word.start < end, word.end > start else { return word }
            // A language/text edit may yield the same token. Retain its identity for a manual
            // note assignment until realignment, but remove words belonging to a deleted line.
            guard assigned.contains(word.id), let owner = word.owningLyricID(in: lines), liveLines.contains(owner) else { return nil }
            var pending = word
            pending.analysisStale = true
            return pending
        }
        status[AnalysisJob.alignment.rawValue] = "待更新"
    }

    mutating func apply(_ result: JobResult, job: AnalysisJob, range: Range<Double>) {
        let full = range.lowerBound == 0 && range.upperBound >= duration
        let keepSections = marks.contains { $0.kind == "section" && $0.reviewed }
        // A late result only owns its module and interval. Reviewed fields retain their originals.
        let lyrics = job == .alignment ? marks.filter { $0.kind == "lyric" } : []
        // WhisperX only processes complete lines. A selection can cut across a neighbouring lyric.
        let partialLines = Set(lyrics.filter { $0.overlaps(range) && ($0.start < range.lowerBound || $0.end > range.upperBound) }.map(\.id))
        let keepGrid = beatGridLocked == true && (job == .structure || job == .rhythm)
        let kinds = keepGrid ? job.kinds.subtracting(["beat", "downbeat", "rhythm_beat"]) : job.kinds
        let existing = marks.filter { row in
            guard kinds.contains(row.kind), row.measuredIn(range) else { return false }
            if row.kind == "word", !partialLines.isEmpty, let owner = row.owningLyricID(in: lyrics) { return !partialLines.contains(owner) }
            return true
        }
        let existingIDs = Set(existing.map(\.id))
        // Preserve first-match order for overlapping reviews without rescanning thousands
        // of unreviewed pitch frames for every incoming frame on a melody rerun.
        let reviews = Dictionary(grouping: existing.lazy.filter(\.reviewed), by: \.kind)
        let wordPredecessors = job == .alignment ? alignedWordPredecessors(for: result.marks, replacing: existing, lyrics: lyrics) : [:]
        let refreshable = [AnalysisJob.events, .rhythm, .harmony, .repetition, .melody, .emotion, .groove].contains(job)
        let oldRhythmBeats = job == .rhythm ? marks.filter { $0.kind == "rhythm_beat" }.map(\.start) : []
        let previousActivity = job == .events ? melodyVocalActivity : []
        // Constant interval candidates can retain their unanalysed portions.
        // Whole-range summaries and phrases cannot be trimmed this way.
        let splittable: Set<String> = ["event", "chord", "melody_note", "pitch", "tempo"]
        let remaining = existing.filter { splittable.contains($0.kind) && !$0.reviewed }.flatMap { old -> [Mark] in
            guard old.start < range.lowerBound || old.end > range.upperBound else { return [] }
            var pieces: [Mark] = []
            // A periodicity estimate belongs to the original whole note, not
            // to either side of a selection cut out of it.
            var remainder = old
            if old.kind == "melody_note" { remainder.metrics.removeValue(forKey: "vibrato_hz") }
            if old.start < range.lowerBound { var left = remainder; left.end = range.lowerBound; pieces.append(left) }
            if old.end > range.upperBound { var right = remainder; right.id = UUID().uuidString; right.start = range.upperBound; pieces.append(right) }
            return pieces
        }
        // Unlocking explicitly lets the next structure run replace manual points too.
        // Point events have no interval overlap, so the generic review merger cannot deduplicate them.
        marks.removeAll { existingIDs.contains($0.id) && (!$0.reviewed || $0.isBeatPoint)
            && !(keepSections && $0.kind == "section") && !(job == .harmony && !full && $0.kind == "key") }
        marks += remaining
        if job == .groove {
            // Preserve reviewed pairs for inspection. An exact new measurement below reactivates them.
            for i in marks.indices where existingIDs.contains(marks[i].id) && marks[i].kind == "groove_hit" && marks[i].source != "user" {
                marks[i].analysisStale = true
            }
            marks += existing.compactMap { row in
                // A previous grid correction already split off any valid attack.
                if row.analysisStale == true || (row.reviewed && row.source == "user") { return nil }
                return row.grooveRemainder(outside: range)
            }
        }
        for item in result.marks where item.start >= range.lowerBound && item.start < range.upperBound {
            if keepGrid && item.isBeatPoint { continue }
            var row = item
            row.end = min(row.end, range.upperBound)
            if let prior = wordPredecessors[item.id] {
                row.id = prior.id
                if prior.reviewed {
                    if prior.source != "user", let i = marks.firstIndex(where: { $0.id == prior.id }) {
                        row.retainReview(from: prior)
                        marks[i] = row
                    }
                } else { marks.append(row) }
                continue
            }
            if job == .emotion { row.describeMusic2EmoWindow() }
            if job == .harmony && !full && row.kind == "key" { row.kind = "key_region" }
            if row.kind == "section" && (keepSections || !full) { continue }
            if let old = reviews[row.kind]?.first(where: { old in
                if row.kind == "groove_hit" {
                    // Coincident hits are points with zero length, so interval overlap alone cannot refresh them.
                    return old.metrics["drum_s"] == row.metrics["drum_s"] && old.metrics["bass_s"] == row.metrics["bass_s"]
                }
                return old.start < row.end && old.end > row.start &&
                    (row.kind != "event" || old.fields["event_type"]?.value == row.fields["event_type"]?.value)
            }) {
                if refreshable, old.source != "user", old.start == row.start, old.end == row.end, old.relatedIDs == row.relatedIDs,
                   let index = marks.firstIndex(where: { $0.id == old.id }) {
                    for (field, value) in row.fields {
                        marks[index].fields[field, default: ReviewedText()].suggested = value.suggested
                    }
                    if row.kind == "emotion" {
                        marks[index].modelTags = row.modelTags
                        if row.fields["content"] == nil { marks[index].fields["content"]?.suggested = nil }
                    }
                    marks[index].metrics = row.metrics
                    marks[index].source = row.source
                    marks[index].analysisStale = false
                    continue
                }
                // If refreshed boundaries differ, retain the reviewed old event
                // and expose the fresh candidate separately for realignment.
                if refreshable, old.source != "user", let index = marks.firstIndex(where: { $0.id == old.id }) {
                    marks[index].analysisStale = true
                } else { continue }
            }
            marks.append(row)
        }
        if job == .structure && full {
            bpm = result.bpm
            if let stems = result.stems {
                self.stems = stems
                invalidateAnalysis(.groove)
                invalidateAnalysis(.events)
                invalidateAnalysis(.melody)
            }
            if !keepGrid { invalidateAnalysis(.rhythm) }
            for dependent in [AnalysisJob.harmony, .repetition] { invalidateAnalysis(dependent) }
            if sections.isEmpty {
                marks.append(Mark(kind: "section", start: 0, end: duration, source: "initial"))
            }
        }
        if job == .harmony && full { key = result.key }
        if job == .events { invalidateMelody(afterVocalActivity: previousActivity) }
        if job == .rhythm, oldRhythmBeats.sorted() != marks.filter({ $0.kind == "rhythm_beat" }).map(\.start).sorted() {
            // Chord decoding can fall back within a sparse selection. Groove
            // chooses one grid for the entire recording.
            invalidateAnalysis(.harmony, kinds: ["chord"], in: range)
            if !marks.contains(where: { $0.kind == "beat" && $0.analysisStale != true }) { invalidateAnalysis(.groove) }
        }
        if warnings == nil { warnings = [:] }
        warnings?[job.rawValue] = result.warnings ?? []
        if let measured = result.coverage {
            let previous = coverage?[job.rawValue] ?? []
            let retained = previous.flatMap { $0.excluding(range) }
            if coverage == nil { coverage = [:] }
            coverage?[job.rawValue] = retained + measured
        }
        // Local requests may replace aggregates that span the selection. Adjacent
        // local results cannot be used as proof of a completed whole-track run.
        if completedRanges == nil { completedRanges = [:] }
        completedRanges?[job.rawValue] = AnalysisRange(start: range.lowerBound, end: range.upperBound)
        status[job.rawValue] = result.marks.isEmpty ? "无可靠结果" : "完成"
    }

    mutating func invalidateAnalysis(_ job: AnalysisJob, kinds: Set<String>? = nil, in range: Range<Double>? = nil) {
        guard status[job.rawValue] != nil else { return }
        status[job.rawValue] = "待更新"
        completedRanges?.removeValue(forKey: job.rawValue)
        if job == .harmony && (kinds == nil || kinds?.contains("key") == true) { key = nil }
        var survivingAttacks: [Mark] = []
        for index in marks.indices where (kinds ?? job.kinds).contains(marks[index].kind) && marks[index].source != "user" {
            if let range {
                let row = marks[index]
                guard row.measuredIn(range) else { continue }
                // Each attack is a point. Expiring a pair must not erase the
                // opposite stem's attack in a window still reported as measured.
                if row.analysisStale != true, var kept = row.grooveRemainder(outside: range) {
                    kept.id = UUID().uuidString
                    survivingAttacks.append(kept)
                }
            }
            marks[index].analysisStale = true
        }
        marks += survivingAttacks
        let previous = coverage?[job.rawValue] ?? []
        coverage?[job.rawValue] = range.map { scope in previous.flatMap { $0.excluding(scope) } } ?? []
    }

    func summary(for section: Mark) -> String {
        guard section.end > section.start else { return "" }
        let range = section.start..<section.end
        let third = (section.end - section.start) / 3
        let beginning = section.start..<(section.start + third)
        let ending = (section.end - third)..<section.end
        var parts: [String] = []
        if let first = averageMetric("short_lufs", kind: "acoustic", range: beginning),
           let last = averageMetric("short_lufs", kind: "acoustic", range: ending) {
            let delta = last - first
            parts.append(abs(delta) < 2 ? "响度较平稳" : delta > 0 ? "段尾响度上升" : "段尾响度减弱")
        }
        if let first = averageMetric("onsets_per_s", kind: "acoustic", range: beginning),
           let last = averageMetric("onsets_per_s", kind: "acoustic", range: ending), abs(last - first) >= 1 {
            parts.append(last > first ? "段尾起音更密集" : "段尾起音更稀疏")
        }
        var moods: [String: Double] = [:]
        for row in marks where row.kind == "emotion" && row.overlaps(range) && (row.analysisStale != true || row.fields["label"]?.confirmed != nil) {
            if let mood = row.fields["label"]?.value, !mood.isEmpty {
                moods[mood, default: 0] += min(row.end, section.end) - max(row.start, section.start)
            }
        }
        let dominant = moods.keys.sorted().max { moods[$0, default: 0] < moods[$1, default: 0] }
        if let mood = section.fields["mood"]?.value ?? dominant, !mood.isEmpty {
            parts.append("主要听感 · " + mood)
        }
        if let first = averageMetric("arousal", kind: "emotion", range: beginning),
           let last = averageMetric("arousal", kind: "emotion", range: ending), abs(last - first) >= 1 {
            parts.append(last > first ? "模型唤醒度上升" : "模型唤醒度下降")
        }
        if let note = section.fields["content"]?.value, !note.isEmpty { parts.append(note) }
        return parts.joined(separator: "，")
    }

    private func averageMetric(_ key: String, kind: String, range: Range<Double>) -> Double? {
        var weighted = 0.0
        var covered = 0.0
        for row in marks where row.kind == kind && row.overlaps(range) && row.analysisStale != true {
            guard let value = row.metrics[key] else { continue }
            let overlap = min(row.end, range.upperBound) - max(row.start, range.lowerBound)
            guard overlap > 0 else { continue }
            weighted += value * overlap
            covered += overlap
        }
        // Missing startup windows are unavailable data, never zero loudness.
        return covered >= (range.upperBound - range.lowerBound) * 0.25 && covered > 0 ? weighted / covered : nil
    }

    private func analysis(for section: Mark) -> SectionAnalysis {
        let range = AnalysisRange(start: section.start, end: section.end)
        var scoped = self
        scoped.marks = marks.filter { $0.overlaps(range.interval) }
        let related = scoped.marks.filter { $0.kind == "emotion" || $0.kind == "insight" }
            .sorted { ($0.start, $0.id) < ($1.start, $1.id) }
        let windows = related.filter { $0.kind == "emotion" && ($0.analysisStale != true || $0.fields["label"]?.confirmed != nil) }
        let insights = related.filter { row in
            guard row.kind == "insight", ["label", "content"].contains(where: { row.fields[$0]?.value?.isEmpty == false }) else { return false }
            let category = row.fields["category"]?.value
            return category == "emotion" || category == "section" ||
                (category == "summary" && row.fields["content"]?.origin?.evidenceIDs.contains(section.id) == true)
        }
        return SectionAnalysis(summary: scoped.summary(for: section),
                               metrics: scoped.sectionMetrics(in: [range], includingEmotion: true, includingArrangement: true),
                               emotionWindowIDs: windows.map(\.id), insightIDs: insights.map(\.id))
    }

    func agentMessage(mcpEndpoint: String) throws -> String {
        // The manual fallback preserves the same complete record as the MCP handoff.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let snapshot = String(decoding: try encoder.encode(self), as: UTF8.self)
        let details = [bpm.map { "\($0) BPM" }, key].compactMap { $0 }.joined(separator: " · ")
        return """
        请按时间顺序整理《\(URL(fileURLWithPath: path).lastPathComponent)》的分段与标注。全曲时长 \(duration) 秒，当前保存修订号为 \(revision)。\(details.isEmpty ? "" : " " + details)
        请区分已确认内容（confirmed）、模型或初始建议（suggested）和待核对的人工提示（hint）。

        已连接本机 Music Intelligence Tool MCP（\(mcpEndpoint)）时，请按以下工具名和参数读取最新记录：
        get_music_record {"track_id":"\(trackID)"}
        请保留人工提示，并注明哪些判断需要试听核对。本地音频和分轨仅包含路径，不包含音频文件内容。

        已保存的完整分析记录快照（时间单位为秒）：
        \(snapshot)
        """
    }

    @concurrent func saved(in root: URL, previous: SongRecord?) async throws -> SongRecord {
        var record = self
        try record.save(in: root, previous: previous)
        return record
    }

    mutating func save(in root: URL, previous: SongRecord? = nil) throws {
        let dir = root.appendingPathComponent(trackID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var next = self
        if next.schemaVersion < 7 { next.migrateLegacyKeyRegions() }
        // Status-only saves share the marks array. Section and note edits also leave
        // the inputs of the musical relationships unchanged. Fall back to a full
        // rebuild for insertions, removals, migrations or any other changed input.
        var editedSections: Set<String>?
        if let previous, previous.sectionAnalyses != nil, previous.schemaVersion == next.schemaVersion,
           previous.marks.count == next.marks.count {
            editedSections = []
            if previous.marks != next.marks {
                for (old, new) in zip(previous.marks, next.marks) where old != new {
                    guard old.kind == new.kind, old.kind == "section" || old.kind == "note" else {
                        editedSections = nil
                        break
                    }
                    if new.kind == "section" { editedSections?.insert(new.id) }
                }
            }
        }
        if editedSections == nil { next.refreshMusicalDetails() }
        let beforeReconciliation = next.marks
        next.reconcileCloudResults()
        if next.marks != beforeReconciliation {
            // A newly stale insight can also remove evidence from an emotion turn.
            let reconciled = next.marks
            next.refreshMusicalDetails()
            if next.marks != reconciled { next.reconcileCloudResults() }
        }
        if next.harmonyAnalysis == nil || editedSections?.isEmpty != true {
            next.harmonyAnalysis = next.harmonyReadings()
        }
        if let entries = next.versionComparisons {
            next.versionComparisons = entries.map { entry in
                var checked = entry
                checked.refreshFiles(owner: next.path)
                checked.checkSections(owner: next, root: root)
                checked.refreshDifferences(owner: next)
                return checked
            }
        }
        // A newly stale insight or changed event coverage can affect any section.
        if let editedSections, let previous, next.marks == marks, next.coverage?["events"] == previous.coverage?["events"] {
            next.sectionAnalyses = Dictionary(uniqueKeysWithValues: next.sections.map { section in
                let cached = editedSections.contains(section.id) ? nil : previous.sectionAnalyses?[section.id]
                return (section.id, cached ?? next.analysis(for: section))
            })
        } else {
            next.sectionAnalyses = Dictionary(uniqueKeysWithValues: next.sections.map { ($0.id, next.analysis(for: $0)) })
        }
        next.wholeSongAnalyses = next.listeningAnalyses()
        next.schemaVersion = max(next.schemaVersion, Self.currentSchemaVersion)
        next.revision += 1
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(next).write(to: dir.appendingPathComponent("analysis.json"), options: .atomic)
        self = next
    }
}
