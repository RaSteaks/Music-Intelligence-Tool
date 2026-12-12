import Foundation
import Testing
@testable import MusicIntelligenceTool

@MainActor
struct MusicIntelligenceToolTests {
    @Test func correctedBoundarySurvivesLateResultsAndReopen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var song = SongRecord(url: root.appendingPathComponent("song.wav"), duration: 60)
        let first = try #require(song.sections.first?.id)
        song.split(first, at: 43)
        song.moveBoundary(left: first, to: 41.80)
        let verse = Mark(kind:"lyric",start:43,end:52,source:"Whisper",fields:["label":ReviewedText(suggested:"原词")])
        song.apply(JobResult(marks:[verse]),job:.lyrics,range:0..<60)
        try song.save(in:root)
        let file = root.appendingPathComponent(song.trackID).appendingPathComponent("analysis.json")
        let saved = try JSONDecoder().decode(SongRecord.self,from:Data(contentsOf:file))
        #expect(saved.revision == 1)
        #expect(saved.sections.map(\.start) == [0,41.8])
        #expect(saved.sections.first?.end == 41.8)
        #expect(saved.sections.last?.startConfirmed == true)
        #expect(saved.marks.first(where: { $0.kind=="lyric" })?.label == "原词")
        #expect(saved.hasCompleted(.lyrics, in: 0...60))
        let i = try #require(song.marks.firstIndex(where: { $0.id==verse.id }))
        song.marks[i].fields["label"]?.confirmed = "校对词"
        song.apply(JobResult(marks:[verse]),job:.lyrics,range:0..<60)
        #expect(song.marks.filter { $0.kind=="lyric" }.map(\.label) == ["校对词"])
    }

    @Test func sectionAndLyricOperationsKeepAdjacentTimesAndInvalidateWords() throws {
        var song = SongRecord(url:URL(fileURLWithPath:"/study.wav"),duration:10)
        let id = try #require(song.sections.first?.id)
        song.split(id,at:0); song.split(id,at:10)
        #expect(song.sections.count == 1)
        song.split(id,at:4)
        song.moveBoundary(left:id,to:11)
        #expect(song.sections.first?.end == 4)
        song.mergeNext(id)
        #expect(song.sections.map(\.end) == [10])
        let lyric = Mark.manual("lyric",from:2,to:8,label:"first")
        song.marks += [lyric, Mark(kind:"word", start:2,end:3,source:"WhisperX")]
        song.split(lyric.id,at:5)
        #expect(song.marks.filter { $0.kind=="lyric" }.map(\.label) == ["first",""])
        #expect(!song.marks.contains { $0.kind=="word" })
        #expect(song.status["alignment"] == "待更新")
        song.mergeNext(lyric.id)
        #expect(song.marks.filter { $0.kind=="lyric" }.count == 1)
        // Local analysis joins the same editing workflow: scoped replacement,
        // independent stem lanes and coverage-aware section summaries.
        let activity = Mark(kind: "event", start: 0, end: 10, source: "PCM",
                            fields: ["event_type": ReviewedText(suggested: "vocals")])
        song.marks.append(activity)
        let fresh = Mark(kind: "event", start: 4, end: 6, source: "PCM",
                         fields: ["event_type": ReviewedText(suggested: "vocals")])
        song.apply(JobResult(marks: [fresh]), job: .events, range: 4..<6)
        #expect(song.marks.filter { $0.kind == "event" }.sorted { $0.start < $1.start }.map(\.start) == [0, 4, 6])
        #expect(song.hasCompleted(.events, in: 4...6) && !song.hasCompleted(.events, in: 0...10))
        let eventIndex = try #require(song.marks.firstIndex { $0.id == fresh.id })
        song.marks[eventIndex].fields["label"] = ReviewedText(confirmed: "人声已核对")
        song.apply(JobResult(marks: [], stems: [:]), job: .structure, range: 0..<10)
        #expect(song.marks[eventIndex].analysisStale == true)
        #expect(!song.hasCompleted(.events, in: 4...6))
        song.apply(JobResult(marks: [fresh]), job: .events, range: 4..<6)
        #expect(song.marks.first { $0.id == fresh.id }?.analysisStale == false)
        #expect(song.marks.first { $0.id == fresh.id }?.label == "人声已核对")
        song.marks += [Mark(kind: "chord", start: 0, end: 10, source: "fixture", fields: ["label": ReviewedText(suggested: "C")]),
                       Mark(kind: "key", start: 0, end: 10, source: "fixture", fields: ["label": ReviewedText(suggested: "C major")])]
        song.key = "C major"
        song.apply(JobResult(marks: []), job: .harmony, range: 4..<6)
        #expect(song.hasCompleted(.harmony, in: 4...6) && !song.hasCompleted(.harmony, in: 0...10))
        #expect(song.marks.filter { $0.kind == "chord" }.map(\.start).sorted() == [0, 6])
        #expect(song.key == "C major" && song.marks.contains { $0.kind == "key" && $0.end == 10 })
        song.marks += [Mark(kind: "emotion", start: 0, end: 1, source: "fixture", fields: ["label": ReviewedText(suggested: "紧张")]),
                       Mark(kind: "emotion", start: 1, end: 10, source: "fixture", fields: ["label": ReviewedText(suggested: "平静")]),
                       Mark(kind: "acoustic", start: 8, end: 10, source: "fixture", metrics: ["short_lufs": -10]),
                       Mark(kind: "acoustic", start: 0, end: 2, source: "fixture", metrics: ["short_lufs": -20])]
        let summary = song.summary(for: song.sections[0])
        #expect(summary.contains("段尾响度上升") && summary.contains("主要听感 · 平静"))
        let metrics = song.sectionMetrics(in: AnalysisRange(start: 0, end: 10))
        #expect(metrics["mean_short_lufs"] == -15 && metrics["coverage_short_lufs"] == 0.4)
    }

    @Test func rerunningMelodyPreservesPriorityOfOverlappingReviews() throws {
        var song = SongRecord(url: URL(fileURLWithPath: "/study.wav"), duration: 10)
        let first = Mark.manual("melody_note", from: 2, to: 5, label: "保留人工音符")
        let second = Mark(kind: "melody_note", start: 3, end: 4, source: "fixture",
                          fields: ["label": ReviewedText(suggested: "A4", hint: "重听")])
        let previous = Mark(kind: "pitch", start: 3, end: 3.05, source: "fixture")
        let next = Mark(kind: "pitch", start: 3, end: 3.05, source: "fixture", metrics: ["midi_pitch": 69])
        let detected = Mark(kind: "melody_note", start: 3, end: 4, source: "fixture",
                            fields: ["label": ReviewedText(suggested: "G4")])
        song.marks += [previous, first, second]
        song.apply(JobResult(marks: [detected, next]), job: .melody, range: 3..<4)
        #expect(song.marks.filter { $0.kind == "pitch" } == [next])
        #expect(song.marks.filter { $0.kind == "melody_note" } == [first, second])

        song.marks.removeAll { $0.id == first.id }
        song.apply(JobResult(marks: [detected, next]), job: .melody, range: 3..<4)
        let refreshed = try #require(song.marks.first { $0.id == second.id })
        #expect(refreshed.fields["label"]?.suggested == "G4")
        #expect(refreshed.fields["label"]?.hint == "重听")
    }

    @Test func failedEditLeavesLastRevisionIntactAndNextEditRefreshesSelectionAndSummaries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var song = SongRecord(url: root.appendingPathComponent("song.wav"), duration: 20)
        let first = song.marks[0].id
        song.split(first, at: 10)
        song.marks.append(Mark(kind: "acoustic", start: 10, end: 12, source: "fixture", metrics: ["rms": 0.5]))
        try song.save(in: root)
        let studio = Studio(root: root)
        studio.song = song
        studio.selected = first
        #expect(studio.loopRange == 0...10)

        // Non-finite metrics fail JSON encoding after the edit has already been staged.
        let failed = await studio.edit { $0.marks[0].metrics["rms"] = .nan }
        #expect(!failed && studio.notice != nil && !studio.canUndo)
        #expect(studio.song?.marks == song.marks && studio.song?.revision == song.revision)
        #expect(Studio.savedRecord(in: root, trackID: song.trackID)?.revision == song.revision)

        let saved = await studio.edit { $0.moveBoundary(left: first, to: 12) }
        #expect(saved && studio.loopRange == 0...12)
        let disk = try #require(Studio.savedRecord(in: root, trackID: song.trackID))
        #expect(disk.revision == song.revision + 1)
        #expect(disk.sectionAnalyses?[first]?.metrics["mean_rms"] == 0.5)
        #expect(disk.sectionAnalyses?[song.sections[1].id]?.metrics["mean_rms"] == nil)
        #expect(await studio.undo())
        #expect(studio.loopRange == 0...10 && studio.song?.sectionAnalyses == song.sectionAnalyses)
    }

    @Test func versionWritesPreserveBothQueuedPassagesAndRejectOtherOwners() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let studio = Studio(root: root)
        let audio = try #require(Bundle.main.url(forResource: "Study", withExtension: "wav"))
        let song = SongRecord(url: audio, duration: 10)
        studio.song = song
        let version = VersionComparison(trackID: song.trackID, path: song.path, duration: song.duration,
                                        revisionA: song.revision, fileA: AudioFileStamp(song.path), fileB: AudioFileStamp(song.path))
        let left = VersionPassage(a: AnalysisRange(start: 0, end: 2), confirmed: true)
        let right = VersionPassage(b: AnalysisRange(start: 4, end: 6), confirmed: true)
        let writes = [left, right].map { passage in
            Task {
                try await studio.storeVersion(id: version.id, owner: song.trackID, creating: version) { current, _ in
                    current.passages.append(passage)
                }
            }
        }
        for write in writes { try await write.value }
        await #expect(throws: StudioError.self) {
            try await studio.storeVersion(id: version.id, owner: "another song") { current, _ in
                current.passages.removeAll()
            }
        }
        let stored = try #require(Studio.savedRecord(in: root, trackID: song.trackID))
        #expect(stored.revision == 2 && stored.versionComparisons == studio.song?.versionComparisons)
        let saved = try #require(stored.versionComparisons?.first)
        #expect(Set(saved.passages.map(\.id)) == [left.id, right.id])
    }

    @Test func deletingLyricsRemovesOnlyTargetAndItsWordsAndCanBeUndone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let studio = Studio(root: root)
        let audio = try #require(Bundle.main.url(forResource: "Study", withExtension: "wav"))
        try studio.open(audio)
        let lyric = Mark.manual("lyric", from: 2, to: 4, label: "删除这一句")
        let other = Mark.manual("lyric", from: 4, to: 6, label: "保留这一句")
        let word = Mark(kind: "word", start: 2, end: 3, source: "WhisperX")
        let otherWord = Mark(kind: "word", start: 4, end: 5, source: "WhisperX")
        await studio.edit { $0.marks += [lyric, other, word, otherWord] }
        let original = try #require(studio.song).marks
        studio.select(other)
        await studio.deleteMark(lyric.id)
        #expect(studio.selected == other.id)
        #expect(studio.song?.marks == original.filter { $0.id != lyric.id && $0.id != word.id })
        #expect(studio.song?.status["alignment"] == "待更新")
        #expect(await studio.undo())
        #expect(studio.song?.marks.sorted { $0.id < $1.id } == original.sorted { $0.id < $1.id })

        studio.select(lyric)
        await studio.deleteMark(lyric.id)
        #expect(studio.selected == nil)
        let revision = studio.song?.revision
        await studio.deleteMark(lyric.id)
        await studio.deleteMark("missing")
        #expect(studio.song?.revision == revision)
        try studio.open(audio)
        #expect(studio.song?.marks.contains { $0.id == lyric.id || $0.id == word.id } == false)
        #expect(studio.song?.marks.contains { $0.id == other.id } == true)

        await studio.add("lyric")
        let emptyID = try #require(studio.selected)
        await studio.deleteMark(emptyID)
        #expect(studio.song?.marks.contains { $0.id == emptyID } == false)
        #expect(await studio.undo())
        #expect(studio.song?.marks.contains { $0.id == emptyID } == true)
    }

    @Test func catalogDeletionSupportsAllRecordKindsAndSharedCategories() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let studio = Studio(root: root)
        let audio = try #require(Bundle.main.url(forResource: "Study", withExtension: "wav"))
        try studio.open(audio)
        let kinds = ["note", "emotion", "chord", "key", "key_region", "modulation", "insight", "loudness", "event",
                     "rhythm_summary", "tempo", "repetition", "melody_summary", "melody_note", "melody_phrase", "melody_motif"]
        let records = kinds.map { Mark(kind: $0, start: 2, end: 4, source: "fixture") }
        let eventInsight = Mark(kind: "insight", start: 5, end: 6, source: "fixture",
                                fields: ["category": ReviewedText(suggested: "event")])
        let comparison = Mark(kind: "insight", start: 7, end: 8, source: "fixture",
                              fields: ["label": ReviewedText(suggested: "模型结论", origin: SuggestionOrigin(
                                runID: "comparison", provider: "fixture", model: "fixture", evidenceIDs: [], uncertainty: ""))])
        await studio.edit {
            $0.marks += records + [eventInsight, comparison]
            $0.cloudBatches = [CloudBatch(ranges: [AnalysisRange(start: 7, end: 8)], audioSources: [],
                                         maximumRequests: 2, runIDs: ["comparison"], mode: "models")]
        }
        let before = try #require(studio.song)
        let original = before.marks
        let catalog = CatalogIndex(before)
        #expect(catalog.items("event").contains { $0.id == eventInsight.id })
        #expect(catalog.items("insight").contains { $0.id == eventInsight.id })
        #expect(catalog.items("models").map(\.id) == [comparison.id])
        for mark in records + [eventInsight, comparison] {
            #expect(CatalogCategory.all.contains { catalog.items($0.id).contains { $0.id == mark.id } })
            studio.select(mark)
            await studio.deleteMark(mark.id)
            #expect(studio.selected == nil)
            #expect(studio.song?.marks.sorted { $0.id < $1.id } == original.filter { $0.id != mark.id }.sorted { $0.id < $1.id })
            #expect(await studio.undo())
            #expect(studio.song?.marks.sorted { $0.id < $1.id } == original.sorted { $0.id < $1.id })
        }
        await studio.deleteMark(eventInsight.id)
        await studio.deleteMark(comparison.id)
        try studio.open(audio)
        let saved = try #require(studio.song)
        let savedCatalog = CatalogIndex(saved)
        #expect(!savedCatalog.items("event").contains { $0.id == eventInsight.id })
        #expect(!savedCatalog.items("insight").contains { $0.id == eventInsight.id || $0.id == comparison.id })
        #expect(savedCatalog.items("models").isEmpty)
        #expect(saved.cloudBatches?.first?.runIDs == ["comparison"])
    }

    @Test func deletingSectionsPreservesCoverageAndCanBeUndone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let studio = Studio(root: root)
        try studio.open(#require(Bundle.main.url(forResource: "Study", withExtension: "wav")))
        let original = try #require(studio.song).sections
        try #require(original.count == 3)
        let first = try #require(original.first)
        let middle = original[1]
        let last = try #require(original.last)

        studio.select(middle)
        await studio.deleteMark(middle.id)
        #expect(studio.selected == first.id)
        #expect(studio.song?.sections.map(\.id) == [first.id, last.id])
        #expect(studio.song?.sections.first?.end == last.start)
        await studio.undo()
        #expect(studio.song?.sections == original)

        await studio.deleteMark(first.id)
        #expect(studio.song?.sections.first?.start == first.start)
        #expect(studio.song?.sections.first?.fields == middle.fields)
        await studio.deleteMark(last.id)
        #expect(studio.song?.sections.last?.end == last.end)
        let revision = studio.song?.revision
        await studio.deleteMark(middle.id)
        #expect(studio.song?.sections.map(\.id) == [middle.id])
        #expect(studio.song?.revision == revision)
    }

}
