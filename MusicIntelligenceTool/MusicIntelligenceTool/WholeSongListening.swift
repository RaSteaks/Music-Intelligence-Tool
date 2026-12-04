import Foundation

enum ListeningStage: String, Codable {
    case original, verification, synthesis
}

struct ListeningQuestion: Codable, Equatable {
    var question: String
    var range: AnalysisRange
    var source: CloudAudioSource
    var conflicting: Bool
}

struct ListeningRelation: Codable, Equatable {
    static let types = ["repeat", "variation", "contrast", "return"]
    var type: String
    var ranges: [AnalysisRange]
}

struct ListeningInput: Codable {
    var runID: String
    var stage: ListeningStage
    var target: AnalysisRange
    var status: String
    var questions: [ListeningQuestion]?
    var parentRunIDs: [String]?
    var verifiedQuestion: String?
}

struct WholeSongAnalysis: Codable {
    struct Question: Codable {
        var runID: String
        var detail: ListeningQuestion
        var verificationRunID: String?
        var verdict: String?
    }

    var heardRanges: [AnalysisRange]
    var uploadedAudioRanges: [AnalysisRange]
    var findingRanges: [AnalysisRange]
    var missingRanges: [AnalysisRange]
    var findingIDs: [String]
    var overviewIDs: [String]
    var questions: [Question]
}

extension AnalysisRange {
    func encloses(_ other: AnalysisRange) -> Bool {
        other.start.isFinite && other.end.isFinite && other.start < other.end && other.start >= start && other.end <= end
    }
}

extension CloudAnswer {
    static let listeningCategories = CloudFinding.categories + ["rhythm", "melody", "harmony", "vocal", "dynamics", "relation"]
    static let verificationVerdicts = ["supported", "corrected", "unresolved"]

    func validatedListening(context: CloudContext, stage: ListeningStage) throws -> CloudAnswer {
        let invalid = CloudError.invalidResult("整曲听析返回了无效类别、时间、证据或补听问题。")
        guard let target = context.targetRange, context.range.encloses(target), let questions = listeningQuestions,
              questions.count <= 12, findings.count <= 100 else { throw invalid }
        let inputs = Set(context.items.map(\.id))
        let audio = Set((context.audioReferences ?? []).map(\.id))
        let evidence = inputs.union(audio)
        let isWholeTrack = target.start == 0 && target.end == context.trackDuration
        if !findings.isEmpty && (stage == .synthesis || (stage == .original && isWholeTrack)) {
            guard findings.contains(where: { $0.category == "summary" && $0.start == 0 && abs($0.end - target.end) <= 0.05 })
            else { throw CloudError.invalidResult("整曲返回了局部发现，但缺少完整的全曲概览。") }
        }
        if stage != .original && !questions.isEmpty { throw invalid }
        for question in questions {
            guard question.source != .original, target.encloses(question.range),
                  !question.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  question.question.count <= 1000 else { throw invalid }
        }
        if stage == .verification && findings.count > 1 { throw invalid }
        for finding in findings {
            let range = AnalysisRange(start: finding.start, end: finding.end)
            let refs = Set(finding.evidenceIDs)
            guard Self.listeningCategories.contains(finding.category), context.range.encloses(range),
                  target.interval.contains(finding.start), !refs.isEmpty, refs.isSubset(of: evidence),
                  !finding.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !finding.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let audible = finding.audibleEvidence, !audible.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let interpretation = finding.interpretation, let verdict = finding.verdict,
                  finding.label.count <= 200, finding.content.count <= 6000,
                  interpretation.count <= 6000, audible.count <= 2000, finding.uncertainty.count <= 2000,
                  stage == .synthesis || !refs.isDisjoint(with: audio),
                  stage == .verification ? Self.verificationVerdicts.contains(verdict) : verdict.isEmpty
            else { throw invalid }
            if stage == .synthesis && finding.category != "summary" {
                // Every timed occurrence in a text-only synthesis must be
                // anchored to a cited timed finding, including distant reprises.
                let cited = context.items.filter {
                    let category = $0.fields["category"]?.confirmed ?? $0.fields["category"]?.suggested
                    return refs.contains($0.id) && category != "summary"
                }
                let spans = cited.flatMap { $0.relation?.ranges ?? [AnalysisRange(start: $0.start, end: $0.end)] }
                for occurrence in finding.relation?.ranges ?? [range] where !spans.contains(where: { $0.encloses(occurrence) }) {
                    throw invalid
                }
            }
            if let relation = finding.relation {
                guard finding.category == "relation", ListeningRelation.types.contains(relation.type),
                      (2...32).contains(relation.ranges.count), relation.ranges.first == range,
                      relation.ranges.allSatisfy(context.range.encloses),
                      zip(relation.ranges, relation.ranges.dropFirst()).allSatisfy({ $0.end <= $1.start })
                else { throw invalid }
            } else if finding.category == "relation" { throw invalid }
        }
        return self
    }
}

extension SongRecord {
    func listeningContext(in range: AnalysisRange, options: CloudTaskOptions, stage: ListeningStage) -> CloudContext {
        // Original-audio discovery is independent of local predictions. Later
        // passes receive only the specific findings and source runs they depend on.
        let ids = Set(options.inputInsightIDs)
        let items: [CloudContext.Item] = stage == .original ? [] : marks.compactMap { row in
            guard ids.contains(row.id), row.kind == "insight", row.fields["content"]?.value?.isEmpty == false else { return nil }
            if stage == .verification && row.fields["category"]?.value == "summary" { return nil }
            let spans = row.effectiveListeningRanges
            guard let first = spans.first(where: { $0.start < range.end && $0.end > range.start }) else { return nil }
            let fields = row.fields.mapValues { value in
                CloudContext.Item.Field(suggested: value.suggestionAvailable && row.analysisStale != true ? value.suggested : nil,
                                        confirmed: value.confirmed, hint: value.hint)
            }
            return CloudContext.Item(id: row.id, kind: row.kind, start: max(range.start, first.start),
                                     end: min(range.end, first.end), source: row.source, fields: fields, metrics: [:],
                                     relation: stage == .synthesis ? row.effectiveRelation : nil, runID: row.fields["content"]?.origin?.runID)
        }.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
        let runIDs = Set(options.inputRunIDs ?? [])
        let inputs = (cloudRuns ?? []).compactMap { run -> ListeningInput? in
            guard runIDs.contains(run.id), let priorStage = run.options?.listeningStage else { return nil }
            return ListeningInput(runID: run.id, stage: priorStage, target: run.options?.targetRange ?? run.range,
                                  status: run.status, questions: stage == .synthesis ? run.listeningQuestions : nil,
                                  parentRunIDs: run.options?.inputRunIDs,
                                  verifiedQuestion: priorStage == .verification ? run.options?.question : nil)
        }
        return CloudContext(range: range, status: [:], items: items, question: options.question,
                            audioReferences: options.audioSources.map { CloudAudioReference(id: $0.evidenceID, source: $0, range: range) },
                            missingRanges: options.missingRanges, listeningStage: stage, targetRange: options.targetRange ?? range,
                            trackDuration: duration, listeningInputs: inputs.isEmpty ? nil : inputs)
    }

    func listeningAnalyses() -> [String: WholeSongAnalysis]? {
        let batches = (cloudBatches ?? []).filter { $0.mode == "wholeSong" }
        guard !batches.isEmpty else { return nil }
        let runsByID = Dictionary(grouping: cloudRuns ?? [], by: \.id)
        let insightsByRun = Dictionary(grouping: marks.filter { $0.kind == "insight" }, by: { $0.fields["content"]?.origin?.runID })
        var analyses: [String: WholeSongAnalysis] = [:]
        for batch in batches {
            let runs = batch.runIDs.compactMap { runsByID[$0]?.first }
            let originals = runs.filter { $0.options?.listeningStage == .original && $0.hasCurrentResult }
            let heard = Self.mergedRanges(originals.map { $0.options?.targetRange ?? $0.range })
            // A completed window can include adjacent read-only context. This
            // audio was delivered, while only the target was analyzed for events.
            let uploaded = Self.mergedRanges(originals.flatMap {
                ($0.context?.audioReferences ?? []).filter { $0.source == .original }.map(\.range)
            })
            var missing: [AnalysisRange] = []
            var cursor = 0.0
            for span in heard {
                if cursor < span.start { missing.append(AnalysisRange(start: cursor, end: span.start)) }
                cursor = span.end
            }
            if cursor < duration { missing.append(AnalysisRange(start: cursor, end: duration)) }
            var findings: [Mark] = []
            var overviews: [String] = []
            for run in runs {
                for mark in insightsByRun[run.id] ?? [] {
                    guard let content = mark.fields["content"], content.value?.isEmpty == false,
                          run.hasCurrentResult || content.confirmed != nil else { continue }
                    if mark.fields["category"]?.value == "summary" {
                        // Only an original single-request overview or the final
                        // synthesis describes the entire track.
                        if run.id == batch.summaryRunID || (run.options?.listeningStage == .original
                            && run.options?.targetRange == AnalysisRange(start: 0, end: duration)) {
                            overviews.append(mark.id)
                        }
                    } else { findings.append(mark) }
                }
            }
            let questions = originals.flatMap { run in
                (run.listeningQuestions ?? []).map { question in
                    let verification = runs.last { other in
                        other.options?.listeningStage == .verification && other.hasCurrentResult &&
                        other.options?.inputRunIDs?.contains(run.id) == true && other.options?.question == question.question &&
                        other.range == question.range && other.options?.audioSources == [question.source]
                    }
                    let verdict = verification.flatMap { pass in
                        insightsByRun[pass.id]?.first { $0.fields["content"]?.value?.isEmpty == false }?.fields["verdict"]?.value
                    }
                    return WholeSongAnalysis.Question(runID: run.id, detail: question, verificationRunID: verification?.id,
                                                      verdict: verification == nil ? nil : verdict ?? "unresolved")
                }
            }
            let spans = findings.flatMap(\.effectiveListeningRanges)
            analyses[batch.id] = WholeSongAnalysis(heardRanges: heard, uploadedAudioRanges: uploaded,
                                                   findingRanges: Self.mergedRanges(spans), missingRanges: missing,
                                                   findingIDs: findings.map(\.id), overviewIDs: overviews, questions: questions)
        }
        return analyses
    }
}
