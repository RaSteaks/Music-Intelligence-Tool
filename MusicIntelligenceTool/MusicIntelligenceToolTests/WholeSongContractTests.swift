import Foundation
import Testing
@testable import MusicIntelligenceTool

struct WholeSongContractTests {
    @Test func emptyOriginalRunHasCoverageAndInvalidatesLaterSummary() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("song.wav")
        try Data([0]).write(to: file)
        var song = SongRecord(url: file, duration: 9)
        let sent = AnalysisRange(start: 0, end: 7), owned = AnalysisRange(start: 0, end: 5)
        let options = CloudTaskOptions(audioSources: [.original], listeningStage: .original, targetRange: owned)
        let original = CloudRun(task: .audio, provider: "local", model: "fixture", range: sent, inputRevision: 0,
                                inputFingerprint: try song.cloudInputFingerprint(in: sent, options: options),
                                status: "无可靠结果", context: song.cloudContext(in: sent, options: options),
                                options: options, listeningQuestions: [])
        song.cloudRuns = [original]
        let full = AnalysisRange(start: 0, end: 9)
        let summaryOptions = CloudTaskOptions(listeningStage: .synthesis, inputRunIDs: [original.id])
        let synthesis = CloudRun(task: .overview, provider: "local", model: "text", range: full, inputRevision: 0,
                                 inputFingerprint: try song.cloudInputFingerprint(in: full, options: summaryOptions),
                                 status: "无可靠结果", options: summaryOptions)
        song.cloudRuns?.append(synthesis)
        let batch = CloudBatch(ranges: [owned], audioSources: [.original], maximumRequests: 3,
                               runIDs: [original.id, synthesis.id], summaryRunID: synthesis.id, mode: "wholeSong")
        song.cloudBatches = [batch]
        try song.save(in: directory)
        let result = try #require(song.wholeSongAnalyses?[batch.id])
        #expect(result.heardRanges == [owned] && result.uploadedAudioRanges == [sent])
        #expect(result.missingRanges == [AnalysisRange(start: 5, end: 9)] && result.findingRanges.isEmpty)
        // A summary can depend on an empty source pass without any mark IDs.
        let origin = SuggestionOrigin(runID: original.id, provider: "fixture", model: "fixture",
                                      evidenceIDs: ["audio"], uncertainty: "")
        let first = AnalysisRange(start: 0, end: 1), second = AnalysisRange(start: 3, end: 4)
        song.marks.append(Mark(kind: "insight", start: 0, end: 1, source: "model",
                               fields: ["content": ReviewedText(confirmed: "人工备注", origin: origin)],
                               relation: ListeningRelation(type: "repeat", ranges: [first, second])))
        song.cloudRuns?[0].status = "待更新"
        try song.save(in: directory)
        #expect(song.cloudRuns?.last?.status == "待更新")
        #expect(song.wholeSongAnalyses?[batch.id]?.missingRanges == [full])
        #expect(song.wholeSongAnalyses?[batch.id]?.findingRanges.isEmpty == true)
        let last = song.marks.index(before: song.marks.endIndex)
        #expect(song.wholeSongAnalyses?[batch.id]?.findingIDs == [song.marks[last].id])
        song.marks[last].startConfirmed = true
        song.marks[last].endConfirmed = true
        try song.save(in: directory)
        #expect(song.wholeSongAnalyses?[batch.id]?.findingRanges == [first])
    }

    @Test func listeningScopesEvidenceAndCrossWindowRelations() throws {
        let track = SongRecord(url: URL(fileURLWithPath: "/local/fixture.wav"), duration: 120)
        let target = AnalysisRange(start: 20, end: 55)
        let original = track.cloudContext(in: AnalysisRange(start: 17, end: 58),
                                          options: CloudTaskOptions(audioSources: [.original], listeningStage: .original,
                                                                    targetRange: target))
        #expect(original.items.isEmpty)
        var change = CloudFinding(category: "rhythm", start: 20, end: 23, label: "进入节拍", content: "底鼓加入",
                                  uncertainty: "", evidenceIDs: ["audio"], interpretation: "更紧张",
                                  audibleEvidence: "低频出现规律的敲击", verdict: "")
        let doubt = ListeningQuestion(question: "是否还有人声？", range: .init(start: 31, end: 35), source: .vocals, conflicting: false)
        let answer = CloudAnswer(findings: [change], listeningQuestions: [doubt])
        _ = try answer.validated(context: original, task: .audio)
        change.start = 19
        #expect(throws: CloudError.self) { try CloudAnswer(findings: [change], listeningQuestions: []).validated(context: original, task: .audio) }
        change.start = 20
        change.evidenceIDs = ["audio_vocals"]
        #expect(throws: CloudError.self) { try CloudAnswer(findings: [change], listeningQuestions: []).validated(context: original, task: .audio) }
        let empty = CloudAnswer(findings: [], listeningQuestions: [])
        _ = try empty.validated(context: original, task: .audio)

        let verse = AnalysisRange(start: 20, end: 23)
        let reprise = AnalysisRange(start: 78, end: 81)
        var synthesis = track.cloudContext(in: .init(start: 0, end: 120), options: CloudTaskOptions(listeningStage: .synthesis))
        synthesis.items = [verse, reprise].enumerated().map { index, span in
            CloudContext.Item(id: "phrase\(index)", kind: "insight", start: span.start, end: span.end, source: "model",
                              fields: ["category": .init(suggested: "melody")], metrics: [:])
        }
        change.category = "relation"
        change.relation = ListeningRelation(type: "return", ranges: [verse, reprise])
        change.evidenceIDs = ["phrase0", "phrase1"]
        var summary = change
        summary.category = "summary"
        summary.start = 0
        summary.end = 120
        summary.relation = nil
        _ = try CloudAnswer(findings: [change, summary], listeningQuestions: []).validated(context: synthesis, task: .overview)
        change.evidenceIDs = ["phrase0"]
        #expect(throws: CloudError.self) { try CloudAnswer(findings: [change, summary], listeningQuestions: []).validated(context: synthesis, task: .overview) }
    }
}
