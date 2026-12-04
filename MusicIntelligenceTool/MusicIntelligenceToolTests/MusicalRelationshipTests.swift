import Foundation
import Testing
@testable import MusicIntelligenceTool

@MainActor
struct MusicalRelationshipTests {
    @Test func activityChangesInvalidateOnlyOverlappingAutomaticMelody() throws {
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
        studio.edit { record in
            record.stems = song.stems
            record.marks.append(originalActivity)
            record.apply(JobResult(marks: notes, coverage: [coverage]), job: .melody, range: 0..<8)
        }
        studio.deleteMark(originalActivity.id)
        #expect(studio.song?.marks.first { $0.id == notes[0].id }?.analysisStale == true)
        #expect(studio.song?.marks.first { $0.id == notes[3].id }?.analysisStale != true)
    }
}
