import Foundation
import CryptoKit

enum CloudTaskKind: String, Codable, CaseIterable, Identifiable {
    case interpretation, audio, question, comparison, overview
    var id: Self { self }
    var title: String {
        switch self {
        case .interpretation: "解读已有结果"
        case .audio: "分析选区音频"
        case .question: "核对提示"
        case .comparison: "比较两个段落"
        case .overview: "汇总已有解读"
        }
    }
}

struct AnalysisRange: Codable, Equatable, Sendable {
    var start: Double
    var end: Double
    var duration: Double { end - start }
    var interval: Range<Double> { start..<end }
    func contains(_ row: Mark) -> Bool {
        row.start >= start && row.end <= end && row.overlaps(interval)
    }

    /// Gaps inside this interval, given sorted, disjoint covered ranges.
    func excluding(_ covered: [AnalysisRange]) -> [AnalysisRange] {
        var cursor = start
        var gaps: [AnalysisRange] = []
        for span in covered where span.end > cursor {
            if span.start >= end { break }
            if cursor < span.start { gaps.append(AnalysisRange(start: cursor, end: span.start)) }
            cursor = min(end, span.end)
        }
        if cursor < end { gaps.append(AnalysisRange(start: cursor, end: end)) }
        return gaps
    }
}

struct SourceFileStamp: Equatable {
    let size: Int64
    let modified: TimeInterval
    let fileNumber: UInt64?
    let volumeNumber: UInt64?

    // Saved cloud fingerprints predate file identity checks in the upload preview.
    var cacheStamp: String { "\(size)|\(modified)" }
}

struct SuggestionOrigin: Codable, Equatable {
    var runID: String
    var provider: String
    var model: String
    var evidenceIDs: [String]
    var uncertainty: String
    var stale = false
}

struct CloudRun: Codable, Identifiable {
    var id = UUID().uuidString
    var task: CloudTaskKind
    var provider: String
    var model: String
    var actualModel: String?
    var upstreamProvider: String?
    var range: AnalysisRange
    var inputRevision: Int
    var inputFingerprint: String
    var audioFingerprint: String?
    var requestFingerprint: String?
    var promptVersion = "music-insights-v1"
    var createdAt = Date()
    var finishedAt: Date?
    var status = "准备中"
    var message: String?
    var usage: [String: Double]?
    var context: CloudContext?
    var endpointHost: String?
    var options: CloudTaskOptions?
    var batchID: String?
    var listeningQuestions: [ListeningQuestion]?

    var hasCurrentResult: Bool { status == "完成" || status == "无可靠结果" }
}

/// Only task-relevant data crosses the cloud boundary. Paths, credentials and
/// unrelated marks never appear in this representation.
struct CloudContext: Codable {
    static let maximumBytes = 512 * 1024
    static let detailKinds: Set<String> = ["acoustic", "beat", "rhythm_beat", "downbeat", "onset", "word", "tempo", "melody_note", "groove_hit"]
    struct Item: Codable {
        struct Field: Codable {
            var suggested: String?
            var confirmed: String?
            var hint: String?
        }
        var id: String
        var kind: String
        var start: Double
        var end: Double
        var source: String
        var fields: [String: Field]
        var metrics: [String: Double]
        var relation: ListeningRelation?
        var runID: String?
    }
    var range: AnalysisRange
    var bpm: Double?
    var key: String?
    var status: [String: String]
    var items: [Item]
    var focusRanges: [AnalysisRange]?
    var question: String?
    var audioReferences: [CloudAudioReference]?
    var missingRanges: [AnalysisRange]?
    var warnings: [String: [String]]?
    var coverage: [String: [AnalysisCoverage]]?
    var omittedDetailCounts: [String: Int]?
    var listeningStage: ListeningStage?
    var targetRange: AnalysisRange?
    var trackDuration: Double?
    var listeningInputs: [ListeningInput]?

    func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

struct CloudFinding: Codable {
    static let categories = ["summary", "section", "instrument", "arrangement", "emotion", "lyric", "event"]
    var category: String
    var start: Double
    var end: Double
    var label: String
    var content: String
    var uncertainty: String
    var evidenceIDs: [String]
    var interpretation: String?
    var audibleEvidence: String?
    var verdict: String?
    var relation: ListeningRelation?
}

struct CloudAnswer: Codable {
    var findings: [CloudFinding]
    var listeningQuestions: [ListeningQuestion]?

    func validated(context: CloudContext, task: CloudTaskKind) throws -> CloudAnswer {
        if let stage = context.listeningStage {
            return try validatedListening(context: context, stage: stage)
        }
        let evidence = Set(context.items.map(\.id)).union(context.audioReferences?.map(\.id) ?? (task == .audio ? ["audio"] : []))
        guard findings.count <= 100 else { throw CloudError.invalidResult("分析条目超过上限。") }
        for finding in findings {
            guard CloudFinding.categories.contains(finding.category), finding.start.isFinite, finding.end.isFinite,
                  finding.start >= context.range.start, finding.end <= context.range.end,
                  finding.start < finding.end,
                  !finding.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !(["emotion", "section"].contains(finding.category) && finding.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty),
                  finding.label.count <= 200, finding.content.count <= 6000, finding.uncertainty.count <= 2000,
                  !finding.evidenceIDs.isEmpty, Set(finding.evidenceIDs).isSubset(of: evidence) else {
                throw CloudError.invalidResult("模型返回了越界时间、无效字段或无法定位的证据。")
            }
            if finding.category != "summary", let ranges = context.focusRanges,
               !ranges.contains(where: { finding.start >= $0.start && finding.end <= $0.end }) {
                throw CloudError.invalidResult("模型将音乐事件定位到了未选择的区间。")
            }
        }
        return self
    }
}

extension SongRecord {
    func cloudContext(in range: AnalysisRange, options: CloudTaskOptions? = nil) -> CloudContext {
        if let options, let stage = options.listeningStage {
            return listeningContext(in: range, options: options, stage: stage)
        }
        let requestedScopes = options?.focusRanges ?? []
        let usesExplicitScopes = !requestedScopes.isEmpty
        let scopes = usesExplicitScopes ? requestedScopes : [range]
        let dependencies = Set(options?.inputInsightIDs ?? [])
        let compact = options?.compactContext == true
        let items = marks.filter { row in
            guard (row.kind != "insight" || dependencies.contains(row.id)), row.kind != "pitch" else { return false }
            if compact && CloudContext.detailKinds.contains(row.kind) {
                // Groove summaries replace the automatic hits. Keep individually reviewed attacks as evidence.
                guard row.kind == "groove_hit", row.reviewed || row.source == "user" else { return false }
            }
            // Text and interval measurements cannot be split across disjoint
            // selections. Integrated loudness always belongs to its full span.
            if usesExplicitScopes || row.kind == "loudness" { return scopes.contains { $0.contains(row) } }
            return row.overlaps(range.interval)
        }
            .sorted { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
            .map { row in
                var metrics = row.analysisStale == true ? [:] : row.metrics
                if options != nil && row.kind == "section" {
                    let selected = scopes.map { AnalysisRange(start: max($0.start, row.start), end: min($0.end, row.end)) }.filter { $0.duration > 0 }
                    metrics.merge(sectionMetrics(in: selected, containedSamplesOnly: usesExplicitScopes)) { _, new in new }
                }
                return CloudContext.Item(id: row.id, kind: row.kind, start: max(range.start, row.start),
                                  end: min(range.end, row.end), source: row.source,
                                  fields: row.fields.mapValues { field in
                    CloudContext.Item.Field(suggested: field.suggestionAvailable && row.analysisStale != true ? field.suggested : nil,
                                            confirmed: field.confirmed, hint: field.hint)
                }, metrics: metrics)
            }
        return CloudContext(range: range, bpm: usesExplicitScopes ? nil : bpm, key: usesExplicitScopes ? nil : key,
                            status: usesExplicitScopes ? [:] : status.mapValues { $0.components(separatedBy: " · ").first ?? $0 }, items: items,
                            focusRanges: options.map { $0.focusRanges.isEmpty ? [range] : $0.focusRanges },
                            question: options?.question,
                            audioReferences: options?.audioSources.map { CloudAudioReference(id: $0.evidenceID, source: $0, range: range) },
                            missingRanges: options?.missingRanges,
                            warnings: options == nil || usesExplicitScopes ? nil : cloudWarnings,
                            coverage: options == nil ? nil : coverage?.mapValues { spans in
                                spans.flatMap { span in scopes.map {
                                    AnalysisCoverage(source: span.source, start: max(span.start, $0.start), end: min(span.end, $0.end))
                                }.filter { $0.end > $0.start } }
                            })
    }

    private var cloudWarnings: [String: [String]]? {
        var safe = warnings
        // Legacy groove failures appended the decoder command, including local paths.
        safe?["groove"] = warnings?["groove"]?.map { message in
            if message.hasPrefix("鼓轨未能测量：") { return "鼓轨未能测量。" }
            if message.hasPrefix("贝斯轨未能测量：") { return "贝斯轨未能测量。" }
            return message
        }
        return safe
    }

    func preparedCloudInput(in range: AnalysisRange, options: CloudTaskOptions?) throws -> (context: CloudContext, data: Data) {
        var context = cloudContext(in: range, options: options)
        var data = try context.data()
        guard data.count > CloudContext.maximumBytes else { return (context, data) }

        let reviewedIDs = Set(marks.lazy.filter { $0.reviewed || $0.source == "user" }.map(\.id))
        var omitted: [String: Int] = [:]
        // Items are chronological. Thin each dense series independently so the
        // end of the selection is represented even when the beginning is busy.
        // Section statistics were computed from the full-resolution record.
        while data.count > CloudContext.maximumBytes {
            var seen: [String: Int] = [:]
            let previousCount = context.items.count
            context.items.removeAll { item in
                guard CloudContext.detailKinds.contains(item.kind), !reviewedIDs.contains(item.id) else { return false }
                seen[item.kind, default: 0] += 1
                guard seen[item.kind, default: 0] % 2 == 1 else { return false }
                omitted[item.kind, default: 0] += 1
                return true
            }
            guard context.items.count < previousCount else {
                if options?.listeningStage == .synthesis {
                    throw CloudError.configuration("整曲汇总的必要证据超过 512 KB。首轮分析已保存，可通过 JSON 或 MCP 时间轴按段读取。")
                }
                throw CloudError.configuration("所选范围的必要分析记录仍超过 512 KB，请缩小选区。")
            }
            context.omittedDetailCounts = omitted
            data = try context.data()
        }
        return (context, data)
    }

    @concurrent func cloudRequestInput(in range: AnalysisRange, options: CloudTaskOptions) async throws -> (CloudContext, String) {
        let input = try preparedCloudInput(in: range, options: options)
        return (input.context, try cloudInputFingerprint(data: input.data, options: options))
    }

    @concurrent func backgroundFingerprint(in range: AnalysisRange, options: CloudTaskOptions) async throws -> String {
        try cloudInputFingerprint(in: range, options: options)
    }

    func cloudInputFingerprint(in range: AnalysisRange, options: CloudTaskOptions? = nil) throws -> String {
        try cloudInputFingerprint(data: preparedCloudInput(in: range, options: options).data, options: options)
    }

    func sourceFileStamp() throws -> SourceFileStamp {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return SourceFileStamp(size: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                               modified: (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
                               fileNumber: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
                               volumeNumber: (attributes[.systemNumber] as? NSNumber)?.uint64Value)
    }

    func cloudInputFingerprint(data: Data, options: CloudTaskOptions?) throws -> String {
        var data = data
        // The audio digest is computed for cache reuse before uploading. The
        // file stamp also catches ordinary in-place edits during a live task.
        let stamp = try sourceFileStamp()
        data.append(Data(stamp.cacheStamp.utf8))
        for source in options?.audioSources.filter({ $0 != .original }) ?? [] {
            guard let file = stems[source.rawValue] else { throw CloudError.configuration("缺少\(source.title)，请先运行分轨分析。") }
            let values = try FileManager.default.attributesOfItem(atPath: file)
            data.append(Data("\(source.rawValue)|\((values[.size] as? NSNumber)?.int64Value ?? 0)|\((values[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)".utf8))
        }
        return Self.digest(data)
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func hasCurrentCloudRuns(_ ids: [String]) -> Bool {
        let current = Set((cloudRuns ?? []).filter(\.hasCurrentResult).map(\.id))
        return ids.allSatisfy(current.contains)
    }

    mutating func reconcileCloudResults() {
        guard var runs = cloudRuns else { return }
        // Build the index only if a run needs invalidation. Marks keep the same
        // positions throughout reconciliation, including fields restored by undo.
        lazy var fieldsByRun: [String: [(mark: Int, field: String)]] = {
            var fields: [String: [(mark: Int, field: String)]] = [:]
            for (index, row) in marks.enumerated() {
                for (field, text) in row.fields {
                    guard let origin = text.origin, !origin.stale else { continue }
                    fields[origin.runID, default: []].append((index, field))
                }
            }
            return fields
        }()
        var currentRunIDs = Set<String>()
        var staleRunIDs = Set<String>()
        for index in runs.indices {
            let run = runs[index]
            if run.hasCurrentResult {
                // A successful source run may have returned zero marks. Check those
                // dependencies before encoding and hashing a potentially large context.
                let dependencies = run.options?.inputRunIDs ?? []
                if dependencies.allSatisfy(currentRunIDs.contains),
                   (try? cloudInputFingerprint(in: run.range, options: run.options)) == run.inputFingerprint {
                    currentRunIDs.insert(run.id)
                    continue
                }
                runs[index].status = "待更新"
            }
            guard runs[index].status == "待更新" else { continue }
            staleRunIDs.insert(run.id)
            // Runs only depend on already-existing findings, so append order is
            // dependency order. Propagate before evaluating a later summary.
            for location in fieldsByRun[run.id] ?? [] {
                marks[location.mark].fields[location.field]?.origin?.stale = true
            }
        }
        cloudRuns = runs
        guard !staleRunIDs.isEmpty else { return }
        for index in cloudBatches?.indices ?? 0..<0 where cloudBatches?[index].status == "完成" {
            if cloudBatches?[index].runIDs.contains(where: staleRunIDs.contains) == true {
                cloudBatches?[index].status = "待更新"
            }
        }
    }

    @concurrent mutating func mergeCloudAnswer(_ answer: CloudAnswer, runID: String) async throws {
        try applyCloud(answer, runID: runID)
    }

    mutating func applyCloud(_ answer: CloudAnswer, runID: String) throws {
        guard let index = cloudRuns?.firstIndex(where: { $0.id == runID }), let run = cloudRuns?[index] else {
            throw CloudError.invalidResult("分析任务记录已不存在。")
        }
        let stale = try cloudInputFingerprint(in: run.range, options: run.options) != run.inputFingerprint
        if run.options?.listeningStage == .original {
            cloudRuns?[index].listeningQuestions = answer.listeningQuestions
        }
        for finding in answer.findings {
            let origin = SuggestionOrigin(runID: run.id, provider: run.provider, model: run.actualModel ?? run.model,
                                          evidenceIDs: finding.evidenceIDs, uncertainty: finding.uncertainty, stale: stale)
            // Separate insight marks avoid changing section identities or
            // overwriting confirmed labels while a request is running.
            var fields = ["label": ReviewedText(suggested: finding.label, origin: origin),
                          "content": ReviewedText(suggested: finding.content, origin: origin),
                          "category": ReviewedText(suggested: finding.category, origin: origin)]
            let listening = run.options?.listeningStage != nil
            if listening {
                for (name, value) in [("interpretation", finding.interpretation), ("audibleEvidence", finding.audibleEvidence),
                                      ("verdict", finding.verdict)] {
                    if let value, !value.isEmpty { fields[name] = ReviewedText(suggested: value, origin: origin) }
                }
            }
            marks.append(Mark(kind: "insight", start: finding.start, end: finding.end,
                              source: "\(run.provider)/\(run.actualModel ?? run.model)", fields: fields,
                              relation: listening ? finding.relation : nil))
        }
        cloudRuns?[index].status = stale ? "待更新" : answer.findings.isEmpty ? "无可靠结果" : "完成"
        cloudRuns?[index].finishedAt = Date()
    }
}
