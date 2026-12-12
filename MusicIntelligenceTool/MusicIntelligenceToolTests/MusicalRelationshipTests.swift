import Foundation
import Testing
@testable import MusicIntelligenceTool

@MainActor
struct MusicalRelationshipTests {
    @Test func editingPassageBoundsPreservesUsableManualAnchors() throws {
        let a = AnalysisRange(start: 0, end: 8), b = AnalysisRange(start: 10, end: 20)
        let early = VersionAnchor(a: 1, b: 12, manual: true)
        let middle = VersionAnchor(a: 4, b: 17, manual: true)
        let automatic = VersionAnchor(a: 6, b: 19)
        var passage = VersionPassage(a: a, b: b, confirmed: true, anchors: [early, middle, automatic],
                                     similarity: 0.94, shift: 2)
        let originalID = passage.id
        passage.confirm(a: a, b: b, sectionA: "verse", sectionB: nil)
        #expect(passage.id == originalID && passage.anchors == [early, middle, automatic])
        passage.confirm(a: a, b: AnalysisRange(start: 12, end: 21), sectionA: "verse", sectionB: nil)
        let saved = try JSONDecoder().decode(VersionPassage.self, from: JSONEncoder().encode(passage))
        #expect(saved.anchors == [middle] && saved.position(inB: 4) == 17)
        #expect(saved.confirmed && !saved.stale && saved.similarity == nil && saved.shift == nil)
        passage.stale = true
        passage.confirm(a: passage.a, b: passage.b, sectionA: nil, sectionB: nil)
        #expect(passage.anchors == [middle] && !passage.stale)
        passage.confirm(a: a, b: nil, sectionA: nil, sectionB: nil)
        #expect(passage.anchors.isEmpty)
    }

    @Test func wordOwnersSurviveRealignmentAndRepeatedSyllables() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var song = SongRecord(url: root.appendingPathComponent("song.wav"), duration: 9)
        let line = Mark.manual("lyric", from: 1, to: 4, label: "海海")
        func word(_ start: Double, parent: String? = nil) -> Mark {
            Mark(kind: "word", start: start, end: start + 0.4, source: "WhisperX",
                 fields: ["label": ReviewedText(suggested: "海")], relatedIDs: parent.map { [$0] })
        }
        var first = word(1)
        first.fields["label"]?.confirmed = "海（校对）"
        let second = word(2), orphan = word(6)
        let note = Mark(kind: "melody_note", start: 1.05, end: 1.3, source: "Melodia",
                        fields: ["label": ReviewedText(suggested: "C4"), "audio_source": ReviewedText(suggested: "vocals"),
                                 "word_owner": ReviewedText(confirmed: second.id)], metrics: ["midi_note": 60])
        song.marks += [line, first, second, orphan, note]
        song.apply(JobResult(marks: [word(1.15, parent: line.id), word(2.7, parent: line.id), word(6)]),
                   job: .alignment, range: 0..<9)
        try song.save(in: root)
        let saved = try #require(Studio.savedRecord(in: root, trackID: song.trackID))
        #expect(saved.marks.filter { $0.kind == "word" }.map(\.id) == [first.id, second.id, orphan.id])
        #expect(saved.marks.first { $0.id == first.id }?.label == "海（校对）")
        #expect(saved.marks.first { $0.id == first.id }?.start == 1.15)
        #expect(saved.marks.first { $0.id == second.id }?.start == 2.7)
        #expect(saved.marks.first { $0.id == "word-music/" + second.id }?.relatedIDs?.contains(note.id) == true)
        #expect(saved.marks.first { $0.id == "word-music/" + first.id }?.metrics["note_count"] == nil)

        let index = try #require(song.marks.firstIndex { $0.id == line.id })
        song.marks[index].fields["language"] = ReviewedText(confirmed: "zh")
        song.invalidateWords(from: 1, to: 4)
        song.refreshMusicalDetails()
        #expect(!song.marks.contains { $0.id == "word-music/" + second.id })
        song.apply(JobResult(marks: [word(1.15, parent: line.id), word(2.7, parent: line.id)]), job: .alignment, range: 1..<4)
        // The next selection starts inside the line, so WhisperX does not realign either word in it.
        song.apply(JobResult(marks: [word(6)]), job: .alignment, range: 2..<9)
        try song.save(in: root)
        #expect(song.marks.first { $0.id == "word-music/" + second.id }?.relatedIDs?.contains(note.id) == true)
        song.marks.removeAll { $0.id == line.id }
        song.invalidateWords(from: 1, to: 4)
        #expect(!song.marks.contains { $0.id == second.id })
    }

    @Test func grooveRerunsOwnIndividualAttacksAtSelectionEdges() throws {
        var song = SongRecord(url: URL(fileURLWithPath: "/groove.wav"), duration: 4)
        func pair(_ drum: Double, _ bass: Double) -> Mark {
            Mark(kind: "groove_hit", start: min(drum, bass), end: max(drum, bass), source: "分轨频谱起音",
                 fields: ["label": ReviewedText(suggested: "鼓与贝斯同奏")],
                 metrics: ["drum_s": drum, "bass_s": bass, "bar_beat": 1])
        }
        let left = pair(0.98, 1), right = pair(2, 1.98), reviewed = pair(2.98, 3.01)
        song.apply(JobResult(marks: [left, right, reviewed], coverage: [AnalysisCoverage(source: "drums", start: 0, end: 4)]),
                   job: .groove, range: 0..<4)
        // The narrow selection is in the gap between the attacks and owns neither one.
        song.apply(JobResult(marks: []), job: .groove, range: 0.985..<0.995)
        #expect(song.marks.contains(left))
        let refreshed = Mark(kind: "groove_hit", start: 1, end: 1, source: "分轨频谱起音", metrics: ["bass_s": 1])
        song.apply(JobResult(marks: [refreshed]), job: .groove, range: 1..<2)
        let early = try #require(song.marks.first { $0.id == left.id })
        let late = try #require(song.marks.first { $0.id == right.id })
        #expect(early.start == 0.98 && early.end == 0.98 && early.metrics == ["drum_s": 0.98, "bar_beat": 1])
        #expect(late.start == 2 && late.end == 2 && late.metrics == ["drum_s": 2])
        #expect(song.marks.contains(refreshed))
        let index = try #require(song.marks.firstIndex { $0.id == reviewed.id })
        song.marks[index].fields["label"]?.confirmed = "人工同奏"
        for _ in 0..<2 { song.apply(JobResult(marks: []), job: .groove, range: 3..<4) }
        #expect(song.marks.first { $0.id == reviewed.id }?.label == "人工同奏")
        #expect(song.marks.first { $0.id == reviewed.id }?.analysisStale == true)
        let active = song.marks.filter { $0.kind == "groove_hit" && $0.analysisStale != true }
        #expect(active.filter { $0.metrics["drum_s"] == 2.98 }.count == 1)
    }

    @Test func activityChangesInvalidateOnlyOverlappingAutomaticMelody() async throws {
        var song = SongRecord(url: URL(fileURLWithPath: "/song.wav"), duration: 8)
        song.stems["vocals"] = "/vocals.wav"
        song.setMelodySource("original", in: 2...3)
        func event(_ start: Double, _ end: Double, _ source: String) -> Mark {
            Mark(kind: "event", start: start, end: end, source: "PCM", fields: ["event_type": ReviewedText(suggested: source)])
        }
        let originalActivity = event(1, 2, "vocals")
        song.apply(JobResult(marks: [originalActivity]), job: .events, range: 0..<8)
        let notes = [1, 2, 3, 6].map { start in
            Mark(kind: "melody_note", start: Double(start), end: Double(start) + 0.5, source: "Melodia")
        }
        let coverage = AnalysisCoverage(source: "vocals", start: 0, end: 8)
        song.apply(JobResult(marks: notes, coverage: [coverage]), job: .melody, range: 0..<8)
        // New worker IDs and a change entirely inside pinned audio do not change the input.
        song.apply(JobResult(marks: [event(1, 3, "vocals"), event(4, 6, "drums")]), job: .events, range: 0..<8)
        #expect(song.hasCompleted(.melody, in: 0...8))
        song.apply(JobResult(marks: [event(1, 4, "vocals")]), job: .events, range: 0..<8)
        #expect(!song.hasCompleted(.melody, in: 0...8))
        #expect(song.marks.filter { $0.kind == "melody_note" && $0.analysisStale == true }.map(\.start) == [3])
        #expect(song.coverage?["melody"] == [AnalysisCoverage(source: "vocals", start: 0, end: 3),
                                            AnalysisCoverage(source: "vocals", start: 4, end: 8)])

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let audio = root.appendingPathComponent("song.wav")
        try CloudAudio.testWAV(seconds: 8).write(to: audio)
        let studio = Studio(root: root)
        try studio.open(audio)
        await studio.edit { record in
            record.stems = song.stems
            record.marks.append(originalActivity)
            record.apply(JobResult(marks: notes, coverage: [coverage]), job: .melody, range: 0..<8)
        }
        await studio.deleteMark(originalActivity.id)
        #expect(studio.song?.marks.first { $0.id == notes[0].id }?.analysisStale == true)
        #expect(studio.song?.marks.first { $0.id == notes[3].id }?.analysisStale != true)
    }

    @Test func reviewedTimingDoesNotReactivateStalePitchMeasurements() throws {
        var song = SongRecord(url: URL(fileURLWithPath: "/song.wav"), duration: 4)
        let word = Mark(kind: "word", start: 1, end: 2, source: "WhisperX", fields: ["label": ReviewedText(suggested: "海")])
        var note = Mark(kind: "melody_note", start: 1, end: 1.5, source: "Melodia", startConfirmed: true, endConfirmed: true,
                        fields: ["label": ReviewedText(suggested: "C4"), "audio_source": ReviewedText(suggested: "vocals")],
                        metrics: ["midi_note": 60], analysisStale: true)
        song.marks += [word, note]
        song.refreshMusicalDetails()
        #expect(song.marks.first { $0.kind == "word_music" }?.metrics["note_count"] == nil)
        note.fields["label"]?.confirmed = "人耳校对的音名"
        note.fields["word_owner"] = ReviewedText(confirmed: word.id)
        let evidence = try #require(note.musicEvidence)
        #expect(evidence.start == 1 && evidence.end == 1.5 && evidence.label == "人耳校对的音名")
        #expect(evidence.metrics.isEmpty && evidence.fields["audio_source"] == nil)
        let index = try #require(song.marks.firstIndex { $0.id == note.id })
        song.marks[index] = note
        song.refreshMusicalDetails()
        #expect(song.marks.first { $0.kind == "word_music" }?.fields["content"]?.value == "人耳校对的音名")
        #expect(song.marks[index].metrics["midi_note"] == 60)
    }

    @Test func oldHarmonySelectionsOnlyYieldVerifiableLocalDegrees() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let audio = root.appendingPathComponent("song.wav")
        try CloudAudio.testWAV(seconds: 12).write(to: audio)
        var legacy = SongRecord(url: audio, duration: 12)
        legacy.schemaVersion = 4
        let chord = Mark(kind: "chord", start: 1, end: 10, source: "librosa", fields: ["label": ReviewedText(suggested: "D")])
        func profile(_ from: Double, _ to: Double) -> Mark {
            Mark(kind: "key_region", start: from, end: to, source: "librosa key profile",
                 fields: ["label": ReviewedText(suggested: "D major")])
        }
        let short = profile(1, 3), ambiguous = profile(4, 11), local = profile(4, 8)
        legacy.marks += [chord, short, ambiguous, local]
        legacy.completedRanges = ["harmony": AnalysisRange(start: 4, end: 11)]
        legacy.status["harmony"] = "完成"
        let folder = root.appendingPathComponent(legacy.trackID)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(legacy).write(to: folder.appendingPathComponent("analysis.json"))
        let studio = Studio(root: root)
        try studio.open(audio)
        let migrated = try #require(Studio.savedRecord(in: root, trackID: legacy.trackID))
        #expect(migrated.schemaVersion == SongRecord.currentSchemaVersion && migrated.status["harmony"] == "待更新")
        #expect(migrated.marks.first { $0.id == short.id }?.metrics["aggregate_key"] == 1)
        #expect(migrated.marks.first { $0.id == ambiguous.id }?.metrics["aggregate_key"] == nil)
        #expect(migrated.marks.filter { $0.kind == "local_degree" }.map(\.relatedIDs) == [[chord.id, local.id]])
        let reopened = Studio(root: root)
        try reopened.open(audio)
        #expect(reopened.song?.revision == migrated.revision)
    }
}
