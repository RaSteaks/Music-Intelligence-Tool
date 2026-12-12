import Foundation
import Testing
@testable import MusicIntelligenceTool

private final class TestCredentials: CloudCredentialStore {
    var values: [String: String] = [:]
    func read(_ id: String) throws -> String? { values[id] }
    func write(_ value: String?, for id: String) throws { values[id] = value }
}

private final class CloudFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let process = Process()
    var baseURL = ""

    init(listeningAudio: Bool = false) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Bundle the stdlib-only fixture so the tested app need not read the
        // developer's Desktop checkout or acquire an unrelated TCC permission.
        let script = try #require(Bundle(for: CloudFixture.self).url(forResource: "cloud_fixture_server", withExtension: "py"))
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, root.path] + (listeningAudio ? ["--listening-audio"] : [])
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        for _ in 0..<100 {
            if let port = try? String(contentsOf: root.appendingPathComponent("port"), encoding: .utf8) {
                baseURL = "http://127.0.0.1:\(port)"; return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        stop()
        throw CloudError.configuration("测试 HTTP 服务没有启动。")
    }

    func stop() {
        if process.isRunning { process.terminate(); process.waitUntilExit() }
        try? FileManager.default.removeItem(at: root)
    }

    func connection(path: String = "/v1", style: CloudAPIStyle = .chat) -> ModelConnection {
        var result = ModelConnection()
        result.baseURL = baseURL + path; result.model = "fixture/audio"; result.apiStyle = style
        return result
    }

    func song(seconds: Int = 1) throws -> SongRecord {
        let file = root.appendingPathComponent("private-song.wav")
        try CloudAudio.testWAV(seconds: seconds).write(to: file)
        return SongRecord(url: file, duration: Double(seconds))
    }

    @MainActor func openListeningSong(in studio: Studio) throws {
        let file = root.appendingPathComponent("original.wav")
        var record = SongRecord(url: file, duration: 8)
        record.stems["vocals"] = root.appendingPathComponent("vocals.wav").path
        try record.save(in: studio.root)
        try studio.open(file)
    }
}

@MainActor
struct CloudAnalysisTests {
    @Test func connectionLifecycleKeepsCredentialsOutOfFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let keyID = "unit-test-" + UUID().uuidString
        let keychain = KeychainCredentials()
        defer { try? FileManager.default.removeItem(at: root); try? keychain.write(nil, for: keyID) }
        try keychain.write("not-a-real-key", for: keyID)
        #expect(try keychain.read(keyID) == "not-a-real-key")
        try keychain.write("updated-fixture", for: keyID)
        #expect(try keychain.read(keyID) == "updated-fixture")
        try keychain.write(nil, for: keyID)
        #expect(try keychain.read(keyID) == nil)

        let keys = TestCredentials()
        let store = ExternalModels(directory: root, credentials: keys)
        var connection = ModelConnection(); connection.model = "fixture/audio"
        // Reopen a legacy configuration whose credential account is its connection ID.
        try store.save(connection)
        try keys.write("fixture-secret", for: connection.id)
        try store.recordVerification(connection, task: .audio)
        #expect(store.configuration.connections[0].audioAvailable)
        let file = root.appendingPathComponent("connections.json")
        #expect(try !String(contentsOf: file, encoding: .utf8).contains("fixture-secret"))
        let reopened = ExternalModels(directory: root, credentials: keys)
        #expect(try reopened.key(for: connection) == "fixture-secret")
        connection = reopened.configuration.connections[0]; connection.model = "another-model"
        try reopened.save(connection)
        #expect(!reopened.configuration.connections[0].audioAvailable)
        var retargeted = connection
        retargeted.baseURL = "https://API.OPENAI.COM:443/compatible"
        #expect(try reopened.key(for: retargeted) == "fixture-secret")
        retargeted.baseURL = "https://api.openai.com:8443/v1"
        #expect(throws: CloudError.self) { try reopened.key(for: retargeted) }
        retargeted.baseURL = "https://provider.invalid/v1"
        #expect(throws: CloudError.self) { try reopened.key(for: retargeted) }
        #expect(throws: CloudError.self) { try reopened.save(retargeted) }
        #expect(try reopened.key(for: connection) == "fixture-secret")
        try reopened.save(retargeted, newKey: "replacement-fixture")
        let moved = ExternalModels(directory: root, credentials: keys)
        #expect(try moved.key(for: retargeted) == "replacement-fixture")
        #expect(throws: CloudError.self) { try moved.key(for: connection) }
        #expect(try keys.read(connection.id) == nil)
        #expect(try !String(contentsOf: file, encoding: .utf8).contains("replacement-fixture"))
        try reopened.delete(connection.id)
        #expect(keys.values.isEmpty && reopened.configuration.textConnectionID == nil)
        try Data("broken".utf8).write(to: file)
        let broken = ExternalModels(directory: root, credentials: keys)
        #expect(throws: CloudError.self) { try broken.save(connection) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "broken")
    }

    @Test func textAnalysisPrefersVerifiedConnectionOnTheSameService() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ExternalModels(directory: root, credentials: TestCredentials())
        var audio = ModelConnection(); audio.model = "fixture-audio"
        try store.save(audio)
        try store.recordVerification(audio, task: .audio)

        var otherService = ModelConnection(); otherService.model = "fixture-text"
        otherService.baseURL = "https://other.invalid/v1"
        try store.save(otherService)
        try store.recordVerification(otherService, task: .interpretation)
        #expect(store.configuration.suggestedTextConnectionID == audio.id)

        var text = ModelConnection(); text.model = "fixture-text"
        try store.save(text)
        #expect(store.configuration.suggestedTextConnectionID == audio.id)
        try store.recordVerification(text, task: .interpretation)
        #expect(store.configuration.suggestedTextConnectionID == text.id)
        #expect(store.configuration.textConnectionID == audio.id && store.configuration.audioConnectionID == audio.id)

        try store.recordVerification(audio, task: .interpretation)
        #expect(store.configuration.suggestedTextConnectionID == audio.id)
    }

    @Test func providerContractEnforcesScopeAndRejectsUnusableResponses() async throws {
        let fixture = try await CloudFixture(); defer { fixture.stop() }
        var song = try fixture.song(seconds: 3)
        song.marks = [Mark.manual("section", from: 0, to: 1, label: "first"),
                      Mark.manual("section", from: 1, to: 2, label: "PRIVATE_GAP"),
                      Mark.manual("section", from: 2, to: 3, label: "last"),
                      Mark.manual("note", from: 0.5, to: 2.5, label: "PRIVATE_CROSSING")]
        song.marks += [Mark(kind: "loudness", start: 0, end: 3, source: "fixture", metrics: ["integrated_lufs": -20]),
                       Mark(kind: "acoustic", start: 0, end: 1, source: "fixture", metrics: ["rms": 0.1]),
                       Mark(kind: "acoustic", start: 0.5, end: 1.5, source: "fixture", metrics: ["rms": 0.95]),
                       Mark(kind: "acoustic", start: 1, end: 2, source: "fixture", metrics: ["rms": 0.9]),
                       Mark(kind: "acoustic", start: 2, end: 3, source: "fixture", metrics: ["rms": 0.3])]
        song.bpm = 120
        let context = song.cloudContext(in: AnalysisRange(start: 0, end: 1))
        #expect(!context.items.contains { $0.kind == "loudness" })
        let client = CloudClient()
        #expect(try await client.models(connection: fixture.connection(), key: "fixture-key").first?.supportsAudio == true)
        for style in CloudAPIStyle.allCases {
            for task in [CloudTaskKind.interpretation, .audio] {
                var connection = fixture.connection(style: style)
                connection.provider = .openRouter; connection.outputMode = .schema; connection.upstream = "fixed-provider"
                let result = try await client.analyze(connection: connection, key: "fixture-key", context: context,
                                                      task: task, audio: task == .audio ? CloudAudio.testWAV() : nil)
                #expect(result.answer.findings.count == 1 && result.model == "fixture/audio-v1")
                #expect(result.usage["total_tokens"] == 120)
                let body = try String(contentsOf: fixture.root.appendingPathComponent("last-request.json"), encoding: .utf8)
                #expect(!body.contains("private-song.wav") && !body.contains(fixture.root.path) && !body.contains("fixture-key"))
                #expect(body.contains("input_audio") == (task == .audio))
                #expect(body.contains("fixed-provider"))
            }
        }
        for failure in ["deny", "redirect", "invalid", "truncated"] {
            do {
                _ = try await client.analyze(connection: fixture.connection(path: "/\(failure)/v1"), key: "fixture-key", context: context, task: .interpretation)
                Issue.record("Unexpectedly accepted \(failure)")
            } catch let error as CloudError {
                if ["invalid", "truncated"].contains(failure) {
                    guard case .rejectedResponse(_, _, _, let usage) = error else { Issue.record("Lost usage"); continue }
                    #expect(usage["cost_usd"] == 0.001)
                }
            }
        }
        let comparison = CloudTaskOptions(focusRanges: [AnalysisRange(start: 0, end: 1), AnalysisRange(start: 2, end: 3)], compactContext: true)
        let selected = song.cloudContext(in: AnalysisRange(start: 0, end: 3), options: comparison)
        let selectedJSON = try String(decoding: selected.data(), as: UTF8.self)
        #expect(!selectedJSON.contains("PRIVATE_GAP") && !selectedJSON.contains("PRIVATE_CROSSING"))
        #expect(!selectedJSON.contains("integrated_lufs") && selected.bpm == nil)
        #expect(selected.items.map(\.id) == [song.sections[0].id, song.sections[2].id])
        #expect(selected.items.compactMap { $0.metrics["mean_rms"] } == [0.1, 0.3])
        #expect(selected.items.compactMap { $0.metrics["coverage_rms"] } == [1, 1])
        let invented = CloudAnswer(findings: [CloudFinding(category: "event", start: 1.3, end: 1.5, label: "gap", content: "", uncertainty: "", evidenceIDs: [song.sections[0].id])])
        #expect(throws: CloudError.self) { try invented.validated(context: selected, task: .comparison) }

        let options = CloudTaskOptions(question: "这里是否已经进鼓？", audioSources: [.original, .drums])
        let question = song.cloudContext(in: context.range, options: options)
        let clip = try await CloudAudio.prepare(source: URL(fileURLWithPath: song.path), range: AnalysisRange(start: 0.25, end: 0.75), directory: fixture.root)
        #expect(clip.count >= 48000 && clip.count < 49000)
        let shortStem = fixture.root.appendingPathComponent("short-stem.wav")
        try CloudAudio.testWAV().write(to: shortStem)
        do {
            _ = try await CloudAudio.prepare(source: shortStem, range: AnalysisRange(start: 0, end: 2), directory: fixture.root)
            Issue.record("Incomplete stem coverage was accepted")
        } catch is CloudError { }
        let attachments = try #require(question.audioReferences).map { CloudAudioAttachment(reference: $0, data: CloudAudio.testWAV()) }
        var connection = fixture.connection(); connection.maxAudioSeconds = 1
        #expect(throws: CloudError.self) { try client.makeRequest(connection: connection, key: "fixture-key", context: question, task: .question, attachments: attachments) }
        connection.maxAudioSeconds = 120
        let request = try client.makeRequest(connection: connection, key: "fixture-key", context: question, task: .question, attachments: attachments)
        #expect(try await client.complete(request, style: .chat, context: question, task: .question).answer.findings.count == 1)
    }

    @Test func savedSectionsLinkDetailedCloudFindingsAndEmotionMeasurements() async throws {
        let fixture = try await CloudFixture(); defer { fixture.stop() }
        let song = try fixture.song(seconds: 2)
        let keys = TestCredentials()
        let studio = Studio(root: fixture.root.appendingPathComponent("library"), credentials: keys)
        try studio.open(URL(fileURLWithPath: song.path))
        let window = Mark(kind: "emotion", start: 0.25, end: 0.75, source: "Music2Emo",
                          fields: ["label": ReviewedText(suggested: "平静")], metrics: ["arousal": 3, "valence": 5],
                          modelTags: ["calm", "background"])
        await studio.edit { record in
            record.split(record.sections[0].id, at: 1)
            record.marks.append(window)
        }
        let connection = fixture.connection(path: "/details/v1")
        try studio.externalModels.save(connection, newKey: "fixture-key")
        studio.startCloud(connectionID: connection.id, task: .interpretation, range: AnalysisRange(start: 0, end: 1))
        try await waitForCloud(studio)
        let reopened = Studio(root: studio.root, credentials: keys)
        try reopened.open(URL(fileURLWithPath: song.path))
        let saved = try #require(reopened.song)
        let firstID = saved.sections[0].id
        let detail = try #require(saved.sectionAnalyses?[firstID])
        let insights = saved.marks.filter { detail.insightIDs.contains($0.id) }
        #expect(Set(insights.compactMap { $0.fields["category"]?.value }) == ["emotion", "section"])
        #expect(insights.allSatisfy { $0.fields["content"]?.origin?.evidenceIDs == [firstID] })
        #expect(insights.contains { $0.fields["content"]?.value == "前半段旋律与后半段重复，段尾留出间歇。" })
        #expect(detail.emotionWindowIDs == [window.id] && detail.summary.contains("平静"))
        #expect(detail.metrics["mean_valence"] == 5 && detail.metrics["coverage_arousal"] == 0.5)
        #expect(saved.sectionAnalyses?[saved.sections[1].id]?.insightIDs == [])
        await reopened.edit { record in record.marks.removeAll { $0.id == window.id } }
        let updated = try #require(reopened.song?.sectionAnalyses?[firstID])
        #expect(updated.emotionWindowIDs.isEmpty && updated.insightIDs.isEmpty && updated.metrics["mean_valence"] == nil)
    }

    @Test func grooveDetailFitsCloudRequestsAndLegacyDecoderPathsStayLocal() throws {
        var song = SongRecord(url: URL(fileURLWithPath: "/local/fixture.wav"), duration: 300)
        for i in 0..<2400 {
            let t = Double(i) / 8
            song.marks.append(Mark(kind: "groove_hit", start: t, end: t, source: "分轨频谱起音",
                                   fields: ["label": ReviewedText(suggested: "鼓轨起音")],
                                   metrics: ["drum_s": t, "beat_start_s": floor(t * 2) / 2,
                                             "beat_phase": (t * 2).truncatingRemainder(dividingBy: 1),
                                             "bar_beat": (t * 2).truncatingRemainder(dividingBy: 4) + 1]))
        }
        let reviewed = Mark.manual("groove_hit", from: 10, to: 10, label: "听到的鼓点")
        let summary = Mark(kind: "groove_summary", start: 0, end: 300, source: "分轨频谱起音", metrics: ["drums_count": 2400])
        song.marks += [reviewed, summary]
        song.warnings = ["groove": ["鼓轨未能测量：Command ['ffmpeg', '/private/confidential-take.wav']",
                                   "贝斯轨未能测量：decoder failed for /private/confidential-take.wav", "缺少贝斯轨，未测量该声部。"]]
        let range = AnalysisRange(start: 0, end: 300)
        #expect(try song.cloudContext(in: range, options: CloudTaskOptions()).data().count > CloudContext.maximumBytes)
        var model = ModelConnection()
        model.model = "fixture"
        for compact in [false, true] {
            let input = try song.preparedCloudInput(in: range, options: CloudTaskOptions(compactContext: compact))
            #expect(input.data.count <= CloudContext.maximumBytes)
            #expect(input.context.items.contains { $0.id == reviewed.id } && input.context.items.contains { $0.id == summary.id })
            if !compact { #expect((input.context.omittedDetailCounts?["groove_hit"] ?? 0) > 0) }
            let request = try CloudClient().makeRequest(connection: model, key: "fixture", context: input.context, task: .overview)
            let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
            #expect(!body.contains("confidential-take") && !body.contains("ffmpeg"))
            #expect(input.context.warnings?["groove"] == ["鼓轨未能测量。", "贝斯轨未能测量。", "缺少贝斯轨，未测量该声部。"])
        }
    }

    @Test func denseSelectionFitsOneRequestAndKeepsReviewedEvidence() async throws {
        let fixture = try await CloudFixture(); defer { fixture.stop() }
        let song = try fixture.song()
        let studio = Studio(root: fixture.root.appendingPathComponent("library"), credentials: TestCredentials())
        try studio.open(URL(fileURLWithPath: song.path))
        let connection = fixture.connection()
        try studio.externalModels.save(connection, newKey: "fixture-key")
        let range = AnalysisRange(start: 0, end: 1)
        let options = CloudTaskOptions()
        let reviewed = Mark(kind: "beat", start: 0, end: 0, source: "fixture", startConfirmed: true,
                            fields: ["label": ReviewedText(confirmed: "", hint: "保留此拍")])
        await studio.edit { record in
            record.marks.append(reviewed)
            for index in 0..<5000 {
                let time = Double(index) / 5000
                record.marks.append(Mark(kind: "beat", start: time, end: time, source: "fixture", metrics: ["local_bpm": 120]))
            }
        }
        let original = try #require(studio.song)
        #expect(try original.cloudContext(in: range, options: options).data().count > 512 * 1024)
        studio.startCloud(connectionID: connection.id, task: .interpretation, range: range)
        try await waitForCloud(studio)
        let run = try #require(studio.song?.cloudRuns?.last)
        let sent = try JSONDecoder().decode(CloudContext.self, from: Data(contentsOf: fixture.root.appendingPathComponent("contexts.jsonl")))
        #expect(run.status == "完成" && sent.range == range)
        #expect(try sent.data() == run.context?.data())
        #expect(try sent.data().count <= 512 * 1024)
        let beats = sent.items.filter { $0.kind == "beat" }
        #expect(sent.omittedDetailCounts?["beat"] == 5001 - beats.count)
        #expect(beats.contains { $0.id == reviewed.id && $0.fields["label"]?.confirmed == "" && $0.fields["label"]?.hint == "保留此拍" })
        #expect(beats.contains { $0.start > 0.99 })
        #expect(studio.song?.marks.filter { $0.kind == "beat" }.count == 5001)
        studio.startCloud(connectionID: connection.id, task: .interpretation, range: range)
        try await waitForCloud(studio)
        #expect(requestCount(fixture) == 1)

        await studio.edit { $0.marks.append(.manual("note", from: 0, to: 1, label: String(repeating: "注", count: 180_000))) }
        studio.startCloud(connectionID: connection.id, task: .interpretation, range: range)
        try await waitForCloud(studio)
        #expect(studio.notice?.contains("512 KB") == true && requestCount(fixture) == 1)
    }

    @Test func analysisReviewLifecyclePreservesEditsAndAvoidsRepeatedRequests() async throws {
        let fixture = try await CloudFixture(); defer { fixture.stop() }
        let input = try fixture.song()
        let keys = TestCredentials()
        let studio = Studio(root: fixture.root.appendingPathComponent("library"), credentials: keys)
        try studio.open(URL(fileURLWithPath: input.path))
        let connection = fixture.connection()
        try studio.externalModels.save(connection, newKey: "fixture-key")
        let range = AnalysisRange(start: 0, end: 1)
        studio.startCloud(connectionID: connection.id, task: .audio, range: range)
        #expect(!studio.cloudRunning && studio.notice?.contains("音频能力未知") == true)
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("requests.log").path))
        studio.startCloud(connectionID: connection.id, task: .interpretation, range: range)
        try await waitForCloud(studio)
        try #require(studio.song?.cloudRuns?.last?.status == "完成")
        await studio.edit { record in
            let index = record.marks.firstIndex { $0.kind == "insight" }!
            record.marks[index].fields["label"]?.confirmed = ""
            record.marks[index].fields["content"]?.rejected = true
        }
        studio.startCloud(connectionID: connection.id, task: .interpretation, range: range)
        try await waitForCloud(studio)
        #expect(studio.song?.cloudRuns?.count == 1 && requestCount(fixture) == 1)
        let reopened = Studio(root: studio.root, credentials: keys)
        try reopened.open(URL(fileURLWithPath: input.path))
        #expect(reopened.song?.revision == studio.song?.revision)
        #expect(reopened.song?.marks == studio.song?.marks)
        #expect(reopened.song?.marks.first { $0.kind == "insight" }?.fields["label"]?.value == "")
        #expect(reopened.song?.marks.first { $0.kind == "insight" }?.fields["content"]?.value == nil)

        let slow = fixture.connection(path: "/slow/v1")
        try studio.externalModels.save(slow, newKey: "fixture-key")
        studio.startCloud(connectionID: slow.id, task: .interpretation, range: range)
        try await Task.sleep(for: .milliseconds(100))
        await studio.edit { $0.marks[0].fields["label"]?.confirmed = "运行期间校对" }
        try await waitForCloud(studio)
        #expect(studio.song?.cloudRuns?.last?.status == "待更新")
        #expect(studio.song?.marks[0].label == "运行期间校对")
        studio.startCloud(connectionID: slow.id, task: .interpretation, range: range)
        try await Task.sleep(for: .milliseconds(100)); studio.cancelCloud()
        try await waitForCloud(studio)
        #expect(studio.song?.cloudRuns?.last?.status == "已取消")
        #expect(studio.song?.marks.filter { $0.kind == "insight" }.count == 2)
    }

    @Test func restoredInsightsFromStaleRunsInvalidateDependentSummaries() throws {
        let audio = try #require(Bundle.main.url(forResource: "Study", withExtension: "wav"))
        var song = SongRecord(url: audio, duration: 10)
        let range = AnalysisRange(start: 0, end: 10)
        let source = CloudRun(task: .interpretation, provider: "fixture", model: "fixture", range: range,
                              inputRevision: 0, inputFingerprint: try song.cloudInputFingerprint(in: range), status: "待更新")
        let origin = SuggestionOrigin(runID: source.id, provider: "fixture", model: "fixture", evidenceIDs: [], uncertainty: "")
        let restored = Mark(kind: "insight", start: 1, end: 2, source: "fixture",
                            fields: ["label": ReviewedText(confirmed: "保留校对", origin: origin),
                                     "content": ReviewedText(suggested: "待核对", origin: origin)])
        song.marks.append(restored)
        // Earlier summaries name input marks only. Their fingerprints must already
        // reflect stale suggestions even when undo restored the original fields.
        let options = CloudTaskOptions(inputInsightIDs: [restored.id])
        let summary = CloudRun(task: .overview, provider: "fixture", model: "fixture", range: range, inputRevision: 0,
                               inputFingerprint: try song.cloudInputFingerprint(in: range, options: options),
                               status: "完成", options: options)
        var summaryOrigin = origin
        summaryOrigin.runID = summary.id
        song.marks.append(Mark(kind: "insight", start: 1, end: 2, source: "fixture",
                               fields: ["label": ReviewedText(suggested: "汇总", origin: summaryOrigin)]))
        song.cloudRuns = [source, summary]
        #expect(song.currentInsightIDs(in: [range]) == [restored.id])
        song.reconcileCloudResults()
        #expect(song.cloudRuns?.map(\.status) == ["待更新", "待更新"])
        #expect(song.marks.last?.fields["label"]?.value == nil)
        #expect(song.currentInsightIDs(in: [range]) == [restored.id])
        let reviewed = try #require(song.marks.first { $0.id == restored.id })
        #expect(reviewed.label == "保留校对" && reviewed.fields["content"]?.value == nil)
    }

    @Test func batchWorkflowResumesPartialResultsAndTracksDependencies() async throws {
        let fixture = try await CloudFixture(); defer { fixture.stop() }
        let input = try fixture.song(seconds: 3)
        let studio = Studio(root: fixture.root.appendingPathComponent("library"), credentials: TestCredentials())
        try studio.open(URL(fileURLWithPath: input.path))
        let connection = fixture.connection(path: "/fail-once/v1")
        try studio.externalModels.save(connection, newKey: "fixture-key")
        let song = try #require(studio.song)
        #expect(throws: CloudError.self) { try CloudBatchPlan.make(song: song, connection: connection, windowSeconds: 1, audioSources: [], maximumRequests: 3) }
        let plan = try CloudBatchPlan.make(song: song, connection: connection, windowSeconds: 1, audioSources: [], maximumRequests: 4)
        studio.startCloudBatch(connectionID: connection.id, summaryConnectionID: connection.id, plan: plan)
        try await waitForCloud(studio)
        try #require(studio.song?.cloudBatches?.last?.status == "部分完成")
        #expect(requestCount(fixture) == 2)
        #expect(studio.song?.unanalyzedRanges(in: AnalysisRange(start: 0, end: 3)) == [AnalysisRange(start: 1, end: 3)])
        studio.startCloudBatch(connectionID: connection.id, summaryConnectionID: connection.id, plan: plan)
        try await waitForCloud(studio)
        try #require(studio.song?.cloudBatches?.last?.status == "完成")
        #expect(requestCount(fixture) == 5)
        #expect(studio.song?.cloudBatches?.last?.submittedRequests == 3)
        let summary = try #require(studio.song?.cloudRuns?.last)
        #expect(summary.task == .overview && summary.options?.inputInsightIDs.count == 3)
        #expect(summary.context?.items.filter { $0.kind == "insight" }.count == 3)
        #expect(summary.status == "完成") // Its own output must never invalidate its input.
        #expect(summary.options?.missingRanges.isEmpty == true)
        studio.startCloudBatch(connectionID: connection.id, summaryConnectionID: connection.id, plan: plan)
        try await waitForCloud(studio)
        #expect(requestCount(fixture) == 5 && studio.song?.cloudBatches?.last?.submittedRequests == 0)
        await studio.edit { $0.marks[0].fields["content"] = ReviewedText(hint: "重新核对") }
        #expect(studio.song?.cloudRuns?.first { $0.id == summary.id }?.status == "待更新")
        #expect(studio.song?.cloudBatches?.last?.status == "待更新")
        let slow = fixture.connection(path: "/slow/v1")
        try studio.externalModels.save(slow, newKey: "fixture-key")
        studio.startCloudBatch(connectionID: slow.id, summaryConnectionID: slow.id, plan: plan)
        try await Task.sleep(for: .milliseconds(100)); studio.cancelCloud()
        try await waitForCloud(studio)
        #expect(studio.song?.cloudBatches?.last?.status == "已取消")
        #expect(requestCount(fixture) <= 6)

        let gated = fixture.connection(path: "/gate-second/v1")
        try studio.externalModels.save(gated, newKey: "fixture-key")
        let beforeEdit = requestCount(fixture)
        studio.startCloudBatch(connectionID: gated.id, summaryConnectionID: gated.id, plan: plan, force: true)
        for _ in 0..<100 {
            if requestCount(fixture) >= beforeEdit + 2 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(requestCount(fixture) == beforeEdit + 2)
        await studio.edit { $0.marks.append(.manual("note", from: 0.2, to: 0.4, label: "修改已分析的第一段")) }
        try Data().write(to: fixture.root.appendingPathComponent("release-second"))
        try await waitForCloud(studio)
        #expect(studio.song?.cloudBatches?.last?.status == "部分完成")
        #expect(studio.song?.cloudBatches?.last?.summaryRunID == nil && requestCount(fixture) == beforeEdit + 2)

        // A model comparison is a bounded pair of independent calls on one
        // immutable context, with no implicit third-model judge.
        var second = fixture.connection(style: .responses); second.model = "fixture/second"
        try studio.externalModels.save(second, newKey: "fixture-key")
        let before = requestCount(fixture)
        studio.compareModels(connectionIDs: [connection.id, second.id], task: .interpretation,
                             range: AnalysisRange(start: 0, end: 1), options: CloudTaskOptions())
        try await waitForCloud(studio)
        let comparison = try #require(studio.song?.cloudBatches?.last)
        #expect(comparison.mode == "models" && comparison.status == "完成" && comparison.submittedRequests == 2)
        #expect(requestCount(fixture) == before + 2 && comparison.summaryRunID == nil)
        let inputs = studio.song?.cloudRuns?.filter { comparison.runIDs.contains($0.id) }.map(\.inputFingerprint) ?? []
        #expect(inputs.count == 2 && Set(inputs).count == 1)
    }

    @Test func wholeSongListeningTransmitsFullAudioAndPublishesCoverage() async throws {
        struct Upload: Decodable {
            let stage: String
            let target: AnalysisRange
            let audio: AnalysisRange?
            let duration: Double?
            let probeTime: Double?
            let probeValue: Int?
            let samples: [Int]?
            let source: String?
        }
        let fixture = try await CloudFixture(listeningAudio: true)
        defer { fixture.stop() }
        let studio = Studio(root: fixture.root.appendingPathComponent("library"), credentials: TestCredentials())
        try fixture.openListeningSong(in: studio)
        let whole = AnalysisRange(start: 0, end: 8)
        for style in CloudAPIStyle.allCases {
            let split = style == .responses
            var connection = fixture.connection(path: "/listening/v1", style: style)
            connection.maxAudioSeconds = split ? 4 : 10
            try studio.externalModels.save(connection, newKey: "fixture-key")
            try studio.externalModels.recordVerification(connection, task: .audio)
            let song = try #require(studio.song)
            let allowed: [CloudAudioSource] = split ? [.vocals] : []
            let plan = try WholeSongPlan.make(song: song, connection: connection, allowedStems: allowed, maximumRequests: 12)
            let before = requestCount(fixture)
            studio.startWholeSong(connectionID: connection.id, summaryConnectionID: connection.id, plan: plan)
            try await waitForCloud(studio)
            let batch = try #require(studio.song?.cloudBatches?.last)
            try #require(batch.status == "完成", "Whole-song analysis ended with \(batch.status): \(batch.message ?? "")")
            let analysis = try #require(studio.song?.wholeSongAnalyses?[batch.id])
            #expect(analysis.heardRanges == [whole] && analysis.missingRanges.isEmpty && !analysis.findingIDs.isEmpty)
            #expect(!analysis.overviewIDs.isEmpty)
            let disk = try #require(Studio.savedRecord(in: studio.root, trackID: song.trackID))
            #expect(disk.revision == studio.song?.revision && disk.wholeSongAnalyses?[batch.id]?.overviewIDs == analysis.overviewIDs)
            let log = try String(contentsOf: fixture.root.appendingPathComponent("listening.jsonl"), encoding: .utf8)
            let uploads = try log.split(separator: "\n").dropFirst(before).map {
                try JSONDecoder().decode(Upload.self, from: Data($0.utf8))
            }
            #expect(uploads.count == plan.requestCount)
            let originals = uploads.filter { $0.stage == "original" }
            #expect(originals.map(\.target) == plan.windows.map(\.target))
            #expect(originals.first?.target.start == 0 && originals.last?.target.end == 8)
            #expect(originals.count == (split ? plan.windows.count : 1))
            for (left, right) in zip(originals, originals.dropFirst()) {
                #expect(left.target.end == right.target.start)
                #expect(try #require(left.audio).end > #require(right.audio).start)
            }
            #expect(uploads.filter { $0.stage == "verification" }.count == (split ? 1 : 0))
            #expect(uploads.filter { $0.stage == "synthesis" }.count == (split ? 1 : 0))
            for upload in uploads where upload.stage != "synthesis" {
                let sent = try #require(upload.audio)
                let duration = try #require(upload.duration)
                #expect(abs(duration - sent.duration) < 0.001)
                let sign = upload.source == "vocals" ? -1 : 1
                let probe = try #require(upload.probeTime)
                #expect(upload.probeValue == sign * (1 + Int(sent.start + probe)) * 1000)
                let seconds = (0..<8).filter { sent.interval.contains(Double($0) + 0.5) }
                #expect(upload.samples == seconds.map { sign * ($0 + 1) * 1000 })
            }
            let sent = requestCount(fixture)
            studio.startWholeSong(connectionID: connection.id, summaryConnectionID: connection.id, plan: plan)
            try await waitForCloud(studio)
            #expect(requestCount(fixture) == sent && studio.song?.cloudBatches?.last?.submittedRequests == 0)
        }
    }

    @Test func wholeSongListeningPreservesSuccessfulEmptyAndPartialResults() async throws {
        let fixture = try await CloudFixture(listeningAudio: true)
        defer { fixture.stop() }
        let studio = Studio(root: fixture.root.appendingPathComponent("library"), credentials: TestCredentials())
        try fixture.openListeningSong(in: studio)
        let whole = AnalysisRange(start: 0, end: 8)
        for path in ["/empty/v1", "/stem-fails/v1", "/stem-removed/v1"] {
            let removedStem = path == "/stem-removed/v1"
            var connection = fixture.connection(path: path)
            if removedStem { connection.maxAudioSeconds = 4 }
            try studio.externalModels.save(connection, newKey: "fixture-key")
            try studio.externalModels.recordVerification(connection, task: .audio)
            let song = try #require(studio.song)
            let plan = try WholeSongPlan.make(song: song, connection: connection, allowedStems: [.vocals], maximumRequests: 12)
            let before = requestCount(fixture)
            studio.startWholeSong(connectionID: connection.id, summaryConnectionID: connection.id, plan: plan)
            if removedStem { try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("vocals.wav")) }
            try await waitForCloud(studio)
            let batch = try #require(studio.song?.cloudBatches?.last)
            let analysis = try #require(studio.song?.wholeSongAnalyses?[batch.id])
            #expect(analysis.heardRanges == [whole] && analysis.missingRanges.isEmpty)
            if path == "/empty/v1" {
                #expect(analysis.findingRanges.isEmpty && analysis.findingIDs.isEmpty)
                #expect(requestCount(fixture) == before + 1)
            } else if removedStem {
                #expect(batch.status == "完成" && !analysis.overviewIDs.isEmpty && !analysis.questions.isEmpty)
                #expect(analysis.questions.allSatisfy { $0.verificationRunID == nil })
                #expect(requestCount(fixture) == before + plan.windows.count + 1)
            } else {
                #expect(!analysis.findingIDs.isEmpty && !analysis.questions.isEmpty)
                #expect(batch.status == "部分完成" && requestCount(fixture) == before + 2)
            }
        }
    }

    @Test func interruptedWholeSongKeepsOnlyCompletedAudioAndResumes() async throws {
        let fixture = try await CloudFixture(listeningAudio: true)
        defer { fixture.stop() }
        let studio = Studio(root: fixture.root.appendingPathComponent("library"), credentials: TestCredentials())
        try fixture.openListeningSong(in: studio)
        for path in ["/fail-once/v1", "/slow/v1"] {
            var connection = fixture.connection(path: path)
            connection.maxAudioSeconds = 4
            try studio.externalModels.save(connection, newKey: "fixture-key")
            try studio.externalModels.recordVerification(connection, task: .audio)
            let song = try #require(studio.song)
            let plan = try WholeSongPlan.make(song: song, connection: connection, allowedStems: [], maximumRequests: 12)
            let before = requestCount(fixture)
            studio.startWholeSong(connectionID: connection.id, summaryConnectionID: connection.id, plan: plan)
            if path == "/slow/v1" {
                for _ in 0..<100 where requestCount(fixture) == before { try await Task.sleep(for: .milliseconds(20)) }
                try #require(requestCount(fixture) == before + 1)
                studio.cancelCloud()
            }
            try await waitForCloud(studio)
            let batch = try #require(studio.song?.cloudBatches?.last)
            let partial = try #require(studio.song?.wholeSongAnalyses?[batch.id])
            let first = try #require(plan.windows.first)
            if path == "/slow/v1" {
                #expect(batch.status == "已取消" && partial.heardRanges.isEmpty && partial.missingRanges == [AnalysisRange(start: 0, end: 8)])
            } else {
                #expect(batch.status == "部分完成" && partial.heardRanges == [first.target] && partial.uploadedAudioRanges == [first.audio])
                #expect(partial.missingRanges == [AnalysisRange(start: first.target.end, end: 8)] && partial.overviewIDs.isEmpty)
                studio.startWholeSong(connectionID: connection.id, summaryConnectionID: connection.id, plan: plan)
                try await waitForCloud(studio)
                let resumed = try #require(studio.song?.cloudBatches?.last)
                #expect(resumed.status == "完成" && resumed.submittedRequests == plan.requestCount - 1)
                #expect(studio.song?.wholeSongAnalyses?[resumed.id]?.missingRanges.isEmpty == true)
            }
        }
    }

    @Test func wholeSongDetectsReplacedSourceWithoutChangingSavedTimeline() async throws {
        let fixture = try await CloudFixture()
        defer { fixture.stop() }
        let library = fixture.root.appendingPathComponent("library")
        let keys = TestCredentials()
        let initial = Studio(root: library, credentials: keys)
        let original = try fixture.song(seconds: 2)
        let file = URL(fileURLWithPath: original.path)
        try initial.open(file)
        await initial.edit { $0.marks.append(.manual("note", from: 1, to: 1.5, label: "保留旧录音的标注")) }
        let connection = fixture.connection()
        try initial.externalModels.save(connection, newKey: "fixture-key")
        try initial.externalModels.recordVerification(connection, task: .audio)
        let studio = Studio(root: library, credentials: keys)
        let recordFile = library.appendingPathComponent(original.trackID).appendingPathComponent("analysis.json")
        for seconds in [4, 1] {
            try CloudAudio.testWAV(seconds: seconds).write(to: file, options: .atomic)
            // First reopen an annotated path, then replace its contents again
            // while it is still open; both must re-probe the actual source.
            try studio.open(file)
            let saved = try Data(contentsOf: recordFile)
            let song = try #require(studio.song)
            let plan = try WholeSongPlan.make(song: song, connection: connection, allowedStems: [], maximumRequests: 1)
            studio.startWholeSong(connectionID: connection.id, summaryConnectionID: nil, plan: plan)
            #expect(!studio.cloudRunning && requestCount(fixture) == 0)
            let message = try #require(studio.notice)
            #expect(message.contains("时长") && message.contains("新文件名"))
            #expect(studio.song?.duration == 2 && studio.song?.cloudBatches == nil)
            #expect(try Data(contentsOf: recordFile) == saved)
        }
        // An equal-duration, equal-size recording cannot take the place of the previewed file.
        try CloudAudio.testWAV(seconds: 2).write(to: file, options: .atomic)
        let preview = try WholeSongPlan.make(song: original, connection: connection, allowedStems: [], maximumRequests: 1)
        let originalDate = try #require(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        var replacement = CloudAudio.testWAV(seconds: 2)
        replacement[100] ^= 0x7f
        try replacement.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: originalDate], ofItemAtPath: file.path)
        studio.startWholeSong(connectionID: connection.id, summaryConnectionID: nil, plan: preview)
        #expect(!studio.cloudRunning && requestCount(fixture) == 0 && studio.song?.cloudBatches == nil)
        #expect(studio.notice?.contains("预览后的原曲文件已变化") == true)

        // Also stop a change after preflight before serving a cache hit or sending audio.
        let plan = try WholeSongPlan.make(song: original, connection: connection, allowedStems: [], maximumRequests: 1)
        studio.startWholeSong(connectionID: connection.id, summaryConnectionID: nil, plan: plan)
        try await waitForCloud(studio)
        try #require(requestCount(fixture) == 1 && studio.song?.cloudBatches?.last?.status == "完成")
        studio.startWholeSong(connectionID: connection.id, summaryConnectionID: nil, plan: plan)
        try CloudAudio.testWAV(seconds: 4).write(to: file, options: .atomic)
        try await waitForCloud(studio)
        let interrupted = try #require(studio.song?.cloudBatches?.last)
        #expect(interrupted.status == "失败" && interrupted.submittedRequests == 0 && requestCount(fixture) == 1)
        #expect(studio.song?.wholeSongAnalyses?[interrupted.id]?.heardRanges.isEmpty == true)
        #expect(studio.song?.marks.contains(where: { $0.label == "保留旧录音的标注" }) == true)
    }

    private func requestCount(_ fixture: CloudFixture) -> Int {
        ((try? String(contentsOf: fixture.root.appendingPathComponent("requests.log"), encoding: .utf8)) ?? "").split(separator: "\n").count
    }

    private func waitForCloud(_ studio: Studio) async throws {
        for _ in 0..<200 {
            if !studio.cloudRunning { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        studio.cancelCloud()
        Issue.record("Cloud task did not finish within 10 seconds")
    }
}
